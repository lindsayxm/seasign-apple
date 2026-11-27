import { applyD1Migrations } from "cloudflare:test";
import { env } from "cloudflare:workers";
import { eq } from "drizzle-orm";
import { drizzle } from "drizzle-orm/d1";
import { afterEach, beforeAll, beforeEach, describe, expect, it, vi } from "vitest";
import { app } from "../src/app.ts";
import { entitlements, user, type Entitlement } from "../src/db/schema.ts";
import { MAX_LOOKUPS_PER_REFRESH, refreshFromApple } from "../src/lib/apple-recheck.ts";
import { APPSTORE_HOSTS, appStoreConfig, appStoreDeadline, APPSTORE_TIMEOUT_MS, TRANSACTION_ID_NOT_FOUND } from "../src/lib/appstore.ts";
import {
  AI_SUBSCRIPTION_PRODUCT_ID,
  SUBSCRIPTION_PRODUCT_ID,
  activeEntitlement,
  recordRecheckedSubscription,
  recordVerifiedSubscription,
  type VerifiedSubscriptionFacts,
} from "../src/lib/entitlements.ts";
import { RATE_LIMITED } from "../src/lib/rate-limit.ts";
import { APPLE_CHECK_LIMITS, APPLE_NOTIFICATIONS_PATH, notifiedTransactionId } from "../src/routes/apple-notifications.ts";
import { signInAs } from "./apple-sign-in.ts";
import { startWorker } from "./start-worker.ts";

startWorker();

// POST /v1/apple/notifications and refreshFromApple (task 228). Apple's App
// Store Server API is a stubbed fetch that checks each request token and
// answers with StatusResponse bodies built here; notifications are built here
// with Apple's V2 shape. THE HARD RULE: a notification's content is never
// trusted (only Apple's answer is recorded), an ID that is not linked makes
// no call to Apple, and anything that cannot be confirmed writes nothing and
// answers 5xx so Apple retries.

const BASE = "https://api.seasign.app";
const BUNDLE_ID = "technology.artisan.seasign";
const KEY_ID = "TESTKEY228";
const ISSUER_ID = "57246542-96fe-1a63-e053-0824d0110228";
const DAY = 86_400_000;
const HOUR = 3_600_000;
const ORIGINAL = "2000000300000001";
const SECOND = "2000000300000002";
const UNKNOWN = "2000000399999999";
const TOKEN = "7d3c1f0a-2b4e-4c6d-8e9f-0a1b2c3d4e5f";

const db = () => drizzle(env.DB);

// ───────────────────────── the In-App Purchase key (test-only) ─────────────────────────

let pem = "";
let publicKey: CryptoKey;

const bytesToBase64 = (bytes: ArrayBuffer | Uint8Array) => btoa(String.fromCharCode(...new Uint8Array(bytes)));
const toBase64url = (text: string) => bytesToBase64(new TextEncoder().encode(text)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
const fromBase64url = (text: string) => Uint8Array.from(atob(text.replace(/-/g, "+").replace(/_/g, "/") + "=".repeat((4 - (text.length % 4)) % 4)), (c) => c.charCodeAt(0));

beforeAll(async () => {
  await applyD1Migrations(env.DB, env.TEST_MIGRATIONS);
  const pair = (await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"])) as CryptoKeyPair;
  const pkcs8 = (await crypto.subtle.exportKey("pkcs8", pair.privateKey)) as ArrayBuffer;
  pem = `-----BEGIN PRIVATE KEY-----\n${bytesToBase64(pkcs8).replace(/(.{64})/g, "$1\n")}\n-----END PRIVATE KEY-----\n`;
  publicKey = pair.publicKey;
});

/** A stand-in for a Rate Limiting binding: records keys, and allows, refuses or throws as told. */
class FakeLimiter {
  keys: string[] = [];
  mode: "allow" | "refuse" | "throw" = "allow";
  async limit({ key }: { key: string }): Promise<{ success: boolean }> {
    this.keys.push(key);
    if (this.mode === "throw") throw new Error("limiter exploded");
    return { success: this.mode !== "refuse" };
  }
}

let perSubscription: FakeLimiter;
let allChecks: FakeLimiter;
let perUser: FakeLimiter;

/** The environment with the App Store secrets and fake limiters (the real local ones count across tests). */
function bindings(extra: Partial<CloudflareBindings> = {}): CloudflareBindings {
  return {
    ...env,
    APPSTORE_KEY: pem,
    APPSTORE_KEY_ID: KEY_ID,
    APPSTORE_ISSUER_ID: ISSUER_ID,
    [APPLE_CHECK_LIMITS.perSubscription.binding]: perSubscription,
    [APPLE_CHECK_LIMITS.all.binding]: allChecks,
    [APPLE_CHECK_LIMITS.perUser.binding]: perUser,
    ...extra,
  } as unknown as CloudflareBindings;
}

const config = () => appStoreConfig(bindings())!;

// ───────────────────────── Apple, stubbed ─────────────────────────

/** A compact JWS with Apple's shape; the signature is not checked by the Worker. */
const jws = (payload: Record<string, unknown>) => `${toBase64url(JSON.stringify({ alg: "ES256", x5c: ["MIIB"] }))}.${toBase64url(JSON.stringify(payload))}.c2lnbmF0dXJl`;

type Item = {
  originalTransactionId?: string;
  status?: number;
  productId?: string;
  bundleId?: string;
  environment?: "Production" | "Sandbox";
  expiresAt?: number | null;
  revokedAt?: number;
  signedAt?: number;
  renewalSignedAt?: number;
  isUpgraded?: unknown;
  token?: string;
};

/** One lastTransactions item. Defaults: active base subscription, a month left, signed a minute ago. */
function item(spec: Item = {}) {
  const now = Date.now();
  const originalTransactionId = spec.originalTransactionId ?? ORIGINAL;
  const environment = spec.environment ?? "Production";
  const transaction: Record<string, unknown> = {
    transactionId: `${originalTransactionId.slice(0, -2)}99`,
    originalTransactionId,
    bundleId: spec.bundleId ?? BUNDLE_ID,
    productId: spec.productId ?? SUBSCRIPTION_PRODUCT_ID,
    expiresDate: spec.expiresAt === undefined ? now + 30 * DAY : spec.expiresAt,
    signedDate: spec.signedAt ?? now - 60_000,
    environment,
    appAccountToken: spec.token ?? TOKEN,
    type: "Auto-Renewable Subscription",
  };
  if (spec.revokedAt !== undefined) transaction.revocationDate = spec.revokedAt;
  if (spec.isUpgraded !== undefined) transaction.isUpgraded = spec.isUpgraded;
  const renewal = { originalTransactionId, autoRenewProductId: spec.productId ?? SUBSCRIPTION_PRODUCT_ID, signedDate: spec.renewalSignedAt ?? spec.signedAt ?? now - 60_000, environment };
  return { originalTransactionId, status: spec.status ?? 1, signedTransactionInfo: jws(transaction), signedRenewalInfo: jws(renewal) };
}

function statusResponse(items: ReturnType<typeof item>[], options: { environment?: "Production" | "Sandbox"; bundleId?: string } = {}) {
  return {
    environment: options.environment ?? "Production",
    bundleId: options.bundleId ?? BUNDLE_ID,
    appAppleId: 6700000000,
    data: [{ subscriptionGroupIdentifier: "21000001", lastTransactions: items }],
  };
}

const appleJson = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers: { "content-type": "application/json" } });
const notFoundHere = () => appleJson({ errorCode: TRANSACTION_ID_NOT_FOUND, errorMessage: "Transaction id not found." }, 404);

type AppleCall = { environment: "Production" | "Sandbox" | "other"; transactionId: string };

/** Stubs fetch as Apple; every request's token is verified (ES256 with the test key, Apple's claims). */
function stubApple(answer: (environment: "Production" | "Sandbox", call: AppleCall) => Response | Promise<Response>) {
  const calls: AppleCall[] = [];
  const problems: string[] = [];
  const spy = vi.spyOn(globalThis, "fetch").mockImplementation(async (input, init) => {
    const request = new Request(input as RequestInfo, init);
    const url = new URL(request.url);
    const environment = url.origin === APPSTORE_HOSTS.Production ? "Production" : url.origin === APPSTORE_HOSTS.Sandbox ? "Sandbox" : "other";
    const match = /^\/inApps\/v1\/subscriptions\/([^/]+)$/.exec(url.pathname);
    const call = { environment, transactionId: match?.[1] ?? "" } as AppleCall;
    calls.push(call);
    if (environment === "other" || !match || request.method !== "GET") {
      problems.push(`unexpected request ${request.method} ${url.origin}${url.pathname}`);
      return new Response("unexpected", { status: 500 });
    }
    const problem = await checkToken(request.headers.get("authorization"));
    if (problem) {
      problems.push(problem);
      return new Response("", { status: 401 });
    }
    return answer(environment, call);
  });
  return { calls, problems, spy };
}

async function checkToken(authorization: string | null): Promise<string | null> {
  if (!authorization?.startsWith("Bearer ")) return "no bearer token";
  const [h, p, s] = authorization.slice(7).split(".");
  if (!h || !p || !s) return "not a JWT";
  const header = JSON.parse(new TextDecoder().decode(fromBase64url(h))) as Record<string, unknown>;
  const claims = JSON.parse(new TextDecoder().decode(fromBase64url(p))) as Record<string, unknown>;
  if (header.alg !== "ES256" || header.kid !== KEY_ID || header.typ !== "JWT") return "bad header";
  if (claims.iss !== ISSUER_ID || claims.aud !== "appstoreconnect-v1" || claims.bid !== BUNDLE_ID) return "bad claims";
  const iat = claims.iat as number;
  if (Math.abs(iat - Date.now() / 1000) > 60) return "bad times";
  const ok = await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, publicKey, fromBase64url(s), new TextEncoder().encode(`${h}.${p}`));
  return ok ? null : "bad signature";
}

// ───────────────────────── notifications, built with Apple's V2 shape ─────────────────────────

type NotificationSpec = {
  type?: string;
  subtype?: string;
  /** The original transaction ID the notification names (in both signed parts). */
  id?: string;
  /** Fields of the decoded transaction that a forger may set. */
  transaction?: Record<string, unknown>;
  status?: number;
  /** Leave out data entirely (a TEST or summary notification). */
  noData?: boolean;
};

function signedPayload(spec: NotificationSpec = {}): string {
  const id = spec.id ?? ORIGINAL;
  const now = Date.now();
  const payload: Record<string, unknown> = {
    notificationType: spec.type ?? "DID_RENEW",
    notificationUUID: crypto.randomUUID(),
    version: "2.0",
    signedDate: now,
  };
  if (spec.subtype) payload.subtype = spec.subtype;
  if (!spec.noData) {
    payload.data = {
      bundleId: BUNDLE_ID,
      environment: "Production",
      status: spec.status ?? 1,
      signedTransactionInfo: jws({
        originalTransactionId: id,
        transactionId: `${id.slice(0, -2)}98`,
        bundleId: BUNDLE_ID,
        productId: SUBSCRIPTION_PRODUCT_ID,
        expiresDate: now + 30 * DAY,
        signedDate: now,
        environment: "Production",
        ...spec.transaction,
      }),
      signedRenewalInfo: jws({ originalTransactionId: id, autoRenewProductId: SUBSCRIPTION_PRODUCT_ID, signedDate: now, environment: "Production" }),
    };
  }
  return jws(payload);
}

function notify(body: unknown = { signedPayload: signedPayload() }, envBindings = bindings(), headers: Record<string, string> = { "content-type": "application/json" }) {
  return app.request(`${BASE}${APPLE_NOTIFICATIONS_PATH}`, { method: "POST", headers, body: typeof body === "string" ? body : JSON.stringify(body) }, envBindings);
}

// ───────────────────────── stored rows ─────────────────────────

const OWNER = "user-228-owner";
const OTHER = "user-228-other";

async function makeUser(id: string) {
  await db()
    .insert(user)
    .values({ id, name: "", email: `${id}@apple.seasign.invalid`, emailVerified: false, updatedAt: new Date() });
}

/** A linked row: active base subscription with days left, signed two days ago, confirmed two hours ago. */
async function linkRow(extra: Partial<Entitlement> = {}): Promise<Entitlement> {
  const now = Date.now();
  const values: Entitlement = {
    originalTransactionId: ORIGINAL,
    userId: OWNER,
    productId: SUBSCRIPTION_PRODUCT_ID,
    environment: "Production",
    state: "active",
    expiresAt: now + 3 * DAY,
    revokedAt: null,
    signedAt: now - 2 * DAY,
    updatedAt: now - 2 * DAY,
    confirmedAt: now - 2 * HOUR,
    ...extra,
  };
  await db().insert(entitlements).values(values);
  return values;
}

const rows = () => db().select().from(entitlements);
const rowOf = async (id: string) => (await db().select().from(entitlements).where(eq(entitlements.originalTransactionId, id)))[0];

/** A D1 binding whose statements matching `pattern` fail. */
function brokenDb(pattern: RegExp) {
  const real = env.DB;
  return new Proxy(real, {
    get(target, property) {
      if (property === "prepare") {
        return (query: string) => {
          if (pattern.test(query)) throw new Error(`D1_ERROR: simulated failure ${ORIGINAL}`);
          return target.prepare(query);
        };
      }
      const value = Reflect.get(target, property, target);
      return typeof value === "function" ? value.bind(target) : value;
    },
  });
}

// ───────────────────────── log capture: nothing secret in any line ─────────────────────────

let logLines: string[] = [];

beforeEach(async () => {
  await db().delete(entitlements);
  await db().delete(user);
  await makeUser(OWNER);
  await makeUser(OTHER);
  appStoreDeadline.ms = APPSTORE_TIMEOUT_MS;
  perSubscription = new FakeLimiter();
  allChecks = new FakeLimiter();
  perUser = new FakeLimiter();
  logLines = [];
  for (const level of ["log", "info", "warn", "error", "debug"] as const) {
    vi.spyOn(console, level).mockImplementation((...args: unknown[]) => {
      logLines.push(args.map((arg) => (arg instanceof Error ? `${arg.message} ${arg.stack ?? ""}` : typeof arg === "string" ? arg : JSON.stringify(arg))).join(" "));
    });
  }
});

afterEach(() => {
  const text = logLines.join("\n");
  for (const secret of [ORIGINAL, SECOND, UNKNOWN, OWNER, OTHER, TOKEN, KEY_ID, ISSUER_ID, pem.split("\n")[1]!.slice(0, 40), "Bearer ey"]) {
    expect(text, `a log line carried ${secret}`).not.toContain(secret);
  }
  expect(text).not.toMatch(/eyJ[A-Za-z0-9_-]{10,}/);
  vi.restoreAllMocks();
});

const RECEIVED = { received: true };
const UNAVAILABLE = { error: "unavailable", message: "Try again later" };

async function expectReceived(response: Response) {
  expect(response.status).toBe(200);
  expect(response.headers.get("cache-control")).toBe("no-store");
  expect(await response.json()).toEqual(RECEIVED);
}

async function expectUnavailable(response: Response) {
  expect(response.status).toBe(503);
  expect(response.headers.get("cache-control")).toBe("no-store");
  expect(await response.json()).toEqual(UNAVAILABLE);
}

// ───────────────────────── each notification ends in Apple's answer ─────────────────────────

describe("POST /v1/apple/notifications: Apple's answer is recorded", () => {
  it("renewal: the new period Apple reports is stored and the row is confirmed", async () => {
    await linkRow({ expiresAt: Date.now() + HOUR });
    const renewedTo = Date.now() + 31 * DAY;
    const apple = stubApple(() => appleJson(statusResponse([item({ expiresAt: renewedTo })])));
    const before = Date.now();
    await expectReceived(await notify({ signedPayload: signedPayload({ type: "DID_RENEW" }) }));
    expect(apple.problems).toEqual([]);
    expect(apple.calls).toEqual([{ environment: "Production", transactionId: ORIGINAL }]);
    const row = await rowOf(ORIGINAL);
    expect(row).toMatchObject({ userId: OWNER, state: "active", expiresAt: renewedTo, revokedAt: null });
    expect(row!.confirmedAt).toBeGreaterThanOrEqual(before);
    expect(row!.updatedAt).toBeGreaterThanOrEqual(before);
    expect(await activeEntitlement(db(), OWNER, Date.now() + 2 * HOUR)).toMatchObject({ status: "active", tier: "base" });
  });

  it("renewal of a lapsed row (a lost renewal notification): Apple's active answer reopens it", async () => {
    await linkRow({ state: "expired", expiresAt: Date.now() - DAY });
    stubApple(() => appleJson(statusResponse([item()])));
    await expectReceived(await notify({ signedPayload: signedPayload({ type: "DID_RENEW", subtype: "BILLING_RECOVERY" }) }));
    expect(await rowOf(ORIGINAL)).toMatchObject({ state: "active" });
    expect((await activeEntitlement(db(), OWNER, Date.now())).status).toBe("active");
  });

  it("expiry: Apple's expired status is stored and access ends", async () => {
    await linkRow({ productId: AI_SUBSCRIPTION_PRODUCT_ID });
    stubApple(() => appleJson(statusResponse([item({ status: 2, productId: AI_SUBSCRIPTION_PRODUCT_ID, expiresAt: Date.now() - HOUR })])));
    await expectReceived(await notify({ signedPayload: signedPayload({ type: "EXPIRED", subtype: "VOLUNTARY" }) }));
    expect(await rowOf(ORIGINAL)).toMatchObject({ state: "expired" });
    expect(await activeEntitlement(db(), OWNER, Date.now())).toEqual({ status: "inactive" });
  });

  it("billing retry: not active (no grace for AI)", async () => {
    await linkRow({ productId: AI_SUBSCRIPTION_PRODUCT_ID });
    stubApple(() => appleJson(statusResponse([item({ status: 3, productId: AI_SUBSCRIPTION_PRODUCT_ID })])));
    await expectReceived(await notify({ signedPayload: signedPayload({ type: "DID_FAIL_TO_RENEW" }) }));
    expect(await rowOf(ORIGINAL)).toMatchObject({ state: "billing_retry" });
    expect(await activeEntitlement(db(), OWNER, Date.now())).toEqual({ status: "inactive" });
  });

  it("refund: Apple's revocation is stored and access ends", async () => {
    await linkRow({ productId: AI_SUBSCRIPTION_PRODUCT_ID });
    const revokedAt = Date.now() - 5 * 60_000;
    stubApple(() => appleJson(statusResponse([item({ status: 5, productId: AI_SUBSCRIPTION_PRODUCT_ID, revokedAt })])));
    await expectReceived(await notify({ signedPayload: signedPayload({ type: "REFUND" }) }));
    expect(await rowOf(ORIGINAL)).toMatchObject({ state: "revoked", revokedAt });
    expect(await activeEntitlement(db(), OWNER, Date.now())).toEqual({ status: "inactive" });
  });

  it("upgrade under the same original transaction ID: the row takes the AI product", async () => {
    await linkRow();
    stubApple(() => appleJson(statusResponse([item({ productId: AI_SUBSCRIPTION_PRODUCT_ID })])));
    await expectReceived(await notify({ signedPayload: signedPayload({ type: "DID_CHANGE_RENEWAL_PREF", subtype: "UPGRADE" }) }));
    expect(await rowOf(ORIGINAL)).toMatchObject({ productId: AI_SUBSCRIPTION_PRODUCT_ID, state: "active" });
    expect(await activeEntitlement(db(), OWNER, Date.now())).toMatchObject({ status: "active", tier: "ai" });
  });

  it("upgrade under a second original transaction ID: the old base row is recorded as upgraded (even with status active), the new one is not linked by it", async () => {
    await linkRow();
    // Apple lists both: the old base subscription marked isUpgraded, and the new AI one, which this account has not linked.
    const apple = stubApple(() =>
      appleJson(statusResponse([item({ isUpgraded: true, status: 1 }), item({ originalTransactionId: SECOND, productId: AI_SUBSCRIPTION_PRODUCT_ID })])),
    );
    await expectReceived(await notify({ signedPayload: signedPayload({ type: "DID_CHANGE_RENEWAL_PREF", subtype: "UPGRADE" }) }));
    expect(apple.calls).toHaveLength(1);
    expect(await rowOf(ORIGINAL)).toMatchObject({ state: "upgraded", productId: SUBSCRIPTION_PRODUCT_ID });
    // Never inserted: linking needs the purchase token (POST /v1/subscription/link).
    expect(await rows()).toHaveLength(1);
    expect(await activeEntitlement(db(), OWNER, Date.now())).toEqual({ status: "inactive" });
  });

  it("upgrade notification naming the new, not yet linked ID: dropped, Apple not called", async () => {
    await linkRow();
    const apple = stubApple(() => appleJson(statusResponse([item()])));
    await expectReceived(await notify({ signedPayload: signedPayload({ id: SECOND, type: "DID_CHANGE_RENEWAL_PREF", subtype: "UPGRADE" }) }));
    expect(apple.calls).toEqual([]);
    expect(await rows()).toHaveLength(1);
  });

  it("a notification for one row also records Apple's answer for the owner's other rows it lists", async () => {
    await linkRow({ productId: AI_SUBSCRIPTION_PRODUCT_ID });
    await linkRow({ originalTransactionId: SECOND });
    const apple = stubApple(() => appleJson(statusResponse([item({ productId: AI_SUBSCRIPTION_PRODUCT_ID }), item({ originalTransactionId: SECOND, isUpgraded: true, status: 2 })])));
    await expectReceived(await notify());
    expect(apple.calls).toHaveLength(1);
    expect(await rowOf(SECOND)).toMatchObject({ state: "upgraded" });
    expect(await rowOf(ORIGINAL)).toMatchObject({ state: "active", productId: AI_SUBSCRIPTION_PRODUCT_ID });
  });

  it("never touches another account's row that Apple's answer happens to list", async () => {
    await linkRow();
    const theirs = await linkRow({ originalTransactionId: SECOND, userId: OTHER });
    stubApple(() => appleJson(statusResponse([item(), item({ originalTransactionId: SECOND, status: 5, revokedAt: Date.now() - 1000 })])));
    await expectReceived(await notify());
    expect(await rowOf(SECOND)).toEqual(theirs);
  });

  it("an identical answer moves only the confirmation time", async () => {
    const signedAt = Date.now() - HOUR;
    const expiresAt = Date.now() + 10 * DAY;
    const stored = await linkRow({ signedAt, expiresAt, confirmedAt: Date.now() - 3 * HOUR });
    stubApple(() => appleJson(statusResponse([item({ signedAt, expiresAt })])));
    const before = Date.now();
    await expectReceived(await notify());
    const row = await rowOf(ORIGINAL);
    expect({ ...row, confirmedAt: 0 }).toEqual({ ...stored, confirmedAt: 0 });
    expect(row!.confirmedAt).toBeGreaterThanOrEqual(before);
  });

  it("a sandbox row is asked of the sandbox host only", async () => {
    await linkRow({ environment: "Sandbox" });
    const apple = stubApple((environment) => (environment === "Sandbox" ? appleJson(statusResponse([item({ environment: "Sandbox", status: 2 })], { environment: "Sandbox" })) : notFoundHere()));
    await expectReceived(await notify());
    expect(apple.calls).toEqual([{ environment: "Sandbox", transactionId: ORIGINAL }]);
    expect(await rowOf(ORIGINAL)).toMatchObject({ state: "expired", environment: "Sandbox" });
  });
});

// ───────────────────────── forged content changes nothing ─────────────────────────

describe("POST /v1/apple/notifications: the content is never trusted", () => {
  it("a forged 'active, AI, a year left' notification does not reopen a row Apple says is expired", async () => {
    await linkRow({ state: "expired", expiresAt: Date.now() - DAY });
    stubApple(() => appleJson(statusResponse([item({ status: 2, expiresAt: Date.now() - DAY })])));
    const forged = signedPayload({ type: "DID_RENEW", status: 1, transaction: { productId: AI_SUBSCRIPTION_PRODUCT_ID, expiresDate: Date.now() + 365 * DAY, signedDate: Date.now() + DAY } });
    await expectReceived(await notify({ signedPayload: forged }));
    expect(await rowOf(ORIGINAL)).toMatchObject({ state: "expired", productId: SUBSCRIPTION_PRODUCT_ID });
    expect(await activeEntitlement(db(), OWNER, Date.now())).toEqual({ status: "inactive" });
  });

  it("a forged refund does not close a row Apple says is active", async () => {
    const stored = await linkRow({ productId: AI_SUBSCRIPTION_PRODUCT_ID });
    stubApple(() => appleJson(statusResponse([item({ productId: AI_SUBSCRIPTION_PRODUCT_ID, expiresAt: stored.expiresAt })])));
    const forged = signedPayload({ type: "REFUND", status: 5, transaction: { revocationDate: Date.now(), productId: AI_SUBSCRIPTION_PRODUCT_ID } });
    await expectReceived(await notify({ signedPayload: forged }));
    expect(await rowOf(ORIGINAL)).toMatchObject({ state: "active", revokedAt: null, productId: AI_SUBSCRIPTION_PRODUCT_ID, expiresAt: stored.expiresAt });
    expect(await activeEntitlement(db(), OWNER, Date.now())).toMatchObject({ status: "active", tier: "ai" });
  });

  it("the notification's own signed transaction, environment and status are not what gets stored", async () => {
    await linkRow();
    // Apple's answer: base, expiring in 7 days. The forger claims AI and revoked; neither lands.
    const expiresAt = Date.now() + 7 * DAY;
    stubApple(() => appleJson(statusResponse([item({ expiresAt })])));
    await expectReceived(await notify({ signedPayload: signedPayload({ status: 5, transaction: { productId: AI_SUBSCRIPTION_PRODUCT_ID, environment: "Sandbox", revocationDate: Date.now() } }) }));
    expect(await rowOf(ORIGINAL)).toMatchObject({ productId: SUBSCRIPTION_PRODUCT_ID, environment: "Production", state: "active", revokedAt: null, expiresAt });
  });
});

// ───────────────────────── unknown IDs, unreadable bodies ─────────────────────────

describe("POST /v1/apple/notifications: what is dropped", () => {
  it("an ID that is not linked: no call to Apple, nothing written, and the same answer as a linked success", async () => {
    await linkRow();
    const apple = stubApple(() => appleJson(statusResponse([item()])));
    const linked = await notify();
    const unknown = await notify({ signedPayload: signedPayload({ id: UNKNOWN }) });
    expect(apple.calls).toEqual([{ environment: "Production", transactionId: ORIGINAL }]);
    expect(unknown.status).toBe(linked.status);
    expect([...unknown.headers.entries()]).toEqual([...linked.headers.entries()]);
    expect(await unknown.text()).toBe(await linked.text());
    expect(await rows()).toHaveLength(1);
    expect(allChecks.keys).toEqual(["all"]);
  });

  const unreadable: [string, unknown][] = [
    ["a body that is not JSON", "{not json"],
    ["JSON that is not an object", "[1,2]"],
    ["no signedPayload", { payload: "x" }],
    ["a signedPayload that is not a JWS", { signedPayload: "not-a-jws" }],
    ["a signedPayload whose payload is not JSON", { signedPayload: `e30.${toBase64url("not json")}.c2ln` }],
    ["a TEST notification (no transaction)", { signedPayload: signedPayload({ type: "TEST", noData: true }) }],
    ["a transaction ID that is not digits", { signedPayload: signedPayload({ id: "../../v1/x" }) }],
    ["a transaction ID that is too long", { signedPayload: signedPayload({ id: "1".repeat(33) }) }],
    ["data with no signed parts", { signedPayload: jws({ notificationType: "DID_RENEW", data: { bundleId: BUNDLE_ID } }) }],
  ];
  for (const [name, body] of unreadable) {
    it(`${name}: answered 200, no call to Apple, no database use`, async () => {
      await linkRow();
      const apple = stubApple(() => appleJson(statusResponse([item()])));
      const prepare = vi.fn(() => {
        throw new Error("no database use expected");
      });
      await expectReceived(await notify(body, bindings({ DB: { prepare } as unknown as D1Database })));
      expect(apple.calls).toEqual([]);
      expect(prepare).not.toHaveBeenCalled();
    });
  }

  it("reads the ID from the renewal info when the transaction is missing", () => {
    const payload = jws({ notificationType: "DID_CHANGE_RENEWAL_STATUS", data: { signedRenewalInfo: jws({ originalTransactionId: ORIGINAL }) } });
    expect(notifiedTransactionId(JSON.stringify({ signedPayload: payload }))).toBe(ORIGINAL);
  });

  it("accepts a body Apple sends without a JSON content type", async () => {
    await linkRow();
    const apple = stubApple(() => appleJson(statusResponse([item()])));
    await expectReceived(await notify({ signedPayload: signedPayload() }, bindings(), { "content-type": "text/plain" }));
    expect(apple.calls).toHaveLength(1);
  });

  it("refuses a body over the size cap before anything is read", async () => {
    await linkRow();
    const apple = stubApple(() => appleJson(statusResponse([item()])));
    const response = await notify({ signedPayload: signedPayload(), pad: "x".repeat(70 * 1024) });
    expect(response.status).toBe(400);
    expect(apple.calls).toEqual([]);
    expect(perSubscription.keys).toEqual([]);
  });
});

// ───────────────────────── failures answer 5xx and write nothing ─────────────────────────

describe("POST /v1/apple/notifications: failures", () => {
  const failures: [string, () => Response | Promise<Response>][] = [
    ["Apple answers 500", () => new Response("", { status: 500 })],
    ["Apple answers 429", () => appleJson({ errorCode: 4290000 }, 429)],
    ["Apple answers 401", () => new Response("", { status: 401 })],
    ["Apple's answer is not readable", () => new Response("{oops", { status: 200 })],
    ["Apple's answer is for another bundle", () => appleJson(statusResponse([item({ status: 5 })], { bundleId: "com.example.other" }))],
    ["Apple's answer leaves the row out", () => appleJson(statusResponse([item({ originalTransactionId: SECOND, status: 5 })]))],
    ["Apple does not know the ID in either environment", () => notFoundHere()],
    [
      "Apple is unreachable",
      () => {
        throw new TypeError(`fetch failed for ${ORIGINAL}`);
      },
    ],
  ];
  for (const [name, answer] of failures) {
    it(`${name}: 503, the row unchanged, not confirmed`, async () => {
      const stored = await linkRow({ productId: AI_SUBSCRIPTION_PRODUCT_ID });
      stubApple(answer);
      await expectUnavailable(await notify());
      expect(await rows()).toEqual([stored]);
    });
  }

  it("Apple timing out: 503, nothing written", async () => {
    const stored = await linkRow();
    appStoreDeadline.ms = 50;
    stubApple(
      (_environment, _call) =>
        new Promise<Response>(() => {
          /* never answers */
        }),
    );
    // The stub ignores the abort signal; the real fetch rejects on abort. Make it reject.
    (globalThis.fetch as unknown as { mockImplementation: (f: (input: RequestInfo, init?: RequestInit) => Promise<Response>) => void }).mockImplementation(
      (_input, init) =>
        new Promise<Response>((_resolve, reject) => {
          init?.signal?.addEventListener("abort", () => reject(new DOMException("aborted", "AbortError")));
        }),
    );
    await expectUnavailable(await notify());
    expect(await rows()).toEqual([stored]);
  });

  it("missing App Store secrets: 503 for every notification, linked or not, readable or not; Apple not called", async () => {
    await linkRow();
    const apple = stubApple(() => appleJson(statusResponse([item()])));
    for (const body of [{ signedPayload: signedPayload() }, { signedPayload: signedPayload({ id: UNKNOWN }) }, "{not json"]) {
      await expectUnavailable(await notify(body, bindings({ APPSTORE_KEY: undefined })));
    }
    expect(apple.calls).toEqual([]);
  });

  it("the database failing on the read: 503, Apple not called", async () => {
    await linkRow();
    const apple = stubApple(() => appleJson(statusResponse([item()])));
    await expectUnavailable(await notify(undefined, bindings({ DB: brokenDb(/select/i) })));
    expect(apple.calls).toEqual([]);
  });

  it("the database failing on the write: 503, the row unchanged", async () => {
    const stored = await linkRow();
    stubApple(() => appleJson(statusResponse([item({ status: 5, revokedAt: Date.now() - 1000 })])));
    await expectUnavailable(await notify(undefined, bindings({ DB: brokenDb(/^update/i) })));
    expect(await rows()).toEqual([stored]);
  });
});

// ───────────────────────── limits on calls to Apple ─────────────────────────

describe("POST /v1/apple/notifications: limits on calls to Apple", () => {
  it("counts every readable ID per subscription before the database is read, linked or not", async () => {
    await linkRow();
    stubApple(() => appleJson(statusResponse([item()])));
    await notify();
    await notify({ signedPayload: signedPayload({ id: UNKNOWN }) });
    expect(perSubscription.keys).toEqual([`otid:${ORIGINAL}`, `otid:${UNKNOWN}`]);
  });

  it("over the per-subscription limit: the same 429 for a linked and an unknown ID, before the database or Apple", async () => {
    await linkRow();
    perSubscription.mode = "refuse";
    const apple = stubApple(() => appleJson(statusResponse([item()])));
    const prepare = vi.fn(() => {
      throw new Error("no database use expected");
    });
    const answers = [];
    for (const id of [ORIGINAL, UNKNOWN]) {
      const response = await notify({ signedPayload: signedPayload({ id }) }, bindings({ DB: { prepare } as unknown as D1Database }));
      expect(response.status).toBe(429);
      expect(response.headers.get("retry-after")).toBe("60");
      answers.push(await response.text());
    }
    expect(JSON.parse(answers[0]!)).toEqual(RATE_LIMITED);
    expect(answers[1]).toBe(answers[0]);
    expect(apple.calls).toEqual([]);
    expect(prepare).not.toHaveBeenCalled();
  });

  it("over the budget of calls to Apple: 503 for a linked ID, nothing written; an unknown ID never reaches the budget", async () => {
    const stored = await linkRow();
    allChecks.mode = "refuse";
    const apple = stubApple(() => appleJson(statusResponse([item({ status: 5, revokedAt: Date.now() })])));
    await expectUnavailable(await notify());
    await expectReceived(await notify({ signedPayload: signedPayload({ id: UNKNOWN }) }));
    expect(apple.calls).toEqual([]);
    expect(allChecks.keys).toEqual(["all"]);
    expect(await rows()).toEqual([stored]);
  });

  it("a limiter that throws or is missing lets the notification through (the limits guard Apple's quota, not access)", async () => {
    await linkRow();
    perSubscription.mode = "throw";
    const apple = stubApple(() => appleJson(statusResponse([item({ status: 2 })])));
    await expectReceived(await notify(undefined, bindings({ [APPLE_CHECK_LIMITS.all.binding]: undefined } as Partial<CloudflareBindings>)));
    expect(apple.calls).toHaveLength(1);
    expect(await rowOf(ORIGINAL)).toMatchObject({ state: "expired" });
  });

  it("is not in the OpenAPI spec (only Apple calls it)", async () => {
    const spec = app.getOpenAPIDocument({ openapi: "3.0.3", info: { title: "t", version: "1" } });
    expect(Object.keys(spec.paths ?? {})).not.toContain(APPLE_NOTIFICATIONS_PATH);
  });
});

// ───────────────────────── refreshFromApple ─────────────────────────

describe("refreshFromApple", () => {
  it("re-asks Apple for every row of the account and records the answers; one answer covers rows it lists", async () => {
    await linkRow();
    await linkRow({ originalTransactionId: SECOND, productId: AI_SUBSCRIPTION_PRODUCT_ID });
    const apple = stubApple(() => appleJson(statusResponse([item({ isUpgraded: true }), item({ originalTransactionId: SECOND, productId: AI_SUBSCRIPTION_PRODUCT_ID })])));
    const now = Date.now();
    expect(await refreshFromApple(db(), config(), OWNER, now)).toEqual({ outcome: "refreshed" });
    expect(apple.calls).toHaveLength(1);
    expect(await rowOf(ORIGINAL)).toMatchObject({ state: "upgraded", confirmedAt: now });
    expect(await rowOf(SECOND)).toMatchObject({ state: "active", confirmedAt: now });
    expect(await activeEntitlement(db(), OWNER, now)).toMatchObject({ status: "active", tier: "ai" });
  });

  it("asks separately for rows one answer does not list (another Apple ID)", async () => {
    await linkRow();
    await linkRow({ originalTransactionId: SECOND });
    const apple = stubApple((_environment, call) => appleJson(statusResponse([item({ originalTransactionId: call.transactionId, status: 2 })])));
    expect(await refreshFromApple(db(), config(), OWNER)).toEqual({ outcome: "refreshed" });
    expect(apple.calls.map((call) => call.transactionId).sort()).toEqual([ORIGINAL, SECOND]);
    expect((await rows()).map((row) => row.state)).toEqual(["expired", "expired"]);
  });

  it("with confirmedBefore asks only about rows confirmed before it, or never", async () => {
    const now = Date.now();
    await linkRow({ confirmedAt: now - 10 * 60_000 });
    await linkRow({ originalTransactionId: SECOND, confirmedAt: null });
    const apple = stubApple((_environment, call) => appleJson(statusResponse([item({ originalTransactionId: call.transactionId })])));
    expect(await refreshFromApple(db(), config(), OWNER, now, { confirmedBefore: now - HOUR })).toEqual({ outcome: "refreshed" });
    expect(apple.calls.map((call) => call.transactionId)).toEqual([SECOND]);
    expect(await rowOf(ORIGINAL)).toMatchObject({ confirmedAt: now - 10 * 60_000 });
    expect(await rowOf(SECOND)).toMatchObject({ confirmedAt: now });
  });

  it("a lost renewal: an expired row is reopened by Apple's active answer", async () => {
    await linkRow({ state: "expired", expiresAt: Date.now() - HOUR });
    stubApple(() => appleJson(statusResponse([item()])));
    expect(await refreshFromApple(db(), config(), OWNER)).toEqual({ outcome: "refreshed" });
    expect((await activeEntitlement(db(), OWNER, Date.now())).status).toBe("active");
  });

  it("a lost refund: an active row is closed by Apple's revoked answer", async () => {
    await linkRow({ productId: AI_SUBSCRIPTION_PRODUCT_ID });
    stubApple(() => appleJson(statusResponse([item({ productId: AI_SUBSCRIPTION_PRODUCT_ID, status: 5, revokedAt: Date.now() - DAY })])));
    expect(await refreshFromApple(db(), config(), OWNER)).toEqual({ outcome: "refreshed" });
    expect(await activeEntitlement(db(), OWNER, Date.now())).toEqual({ status: "inactive" });
  });

  it("Apple failing: unavailable, nothing written, no confirmation", async () => {
    const stored = await linkRow({ state: "expired", expiresAt: Date.now() - HOUR });
    stubApple(() => new Response("", { status: 503 }));
    expect(await refreshFromApple(db(), config(), OWNER)).toEqual({ outcome: "unavailable" });
    expect(await rows()).toEqual([stored]);
    expect((await activeEntitlement(db(), OWNER, Date.now())).status).toBe("inactive");
  });

  it("Apple not knowing a stored row: unavailable, the row left as Apple last described it", async () => {
    const stored = await linkRow({ productId: AI_SUBSCRIPTION_PRODUCT_ID });
    stubApple(() => notFoundHere());
    expect(await refreshFromApple(db(), config(), OWNER)).toEqual({ outcome: "unavailable" });
    expect(await rows()).toEqual([stored]);
  });

  it("one row confirmed and one not: the confirmed one is recorded, the outcome is unavailable", async () => {
    await linkRow();
    const second = await linkRow({ originalTransactionId: SECOND, environment: "Sandbox" });
    stubApple((environment) => (environment === "Production" ? appleJson(statusResponse([item({ status: 2 })])) : notFoundHere()));
    expect(await refreshFromApple(db(), config(), OWNER)).toEqual({ outcome: "unavailable" });
    expect(await rowOf(ORIGINAL)).toMatchObject({ state: "expired" });
    expect(await rowOf(SECOND)).toEqual(second);
  });

  it("missing secrets: unavailable, Apple not called", async () => {
    await linkRow();
    const apple = stubApple(() => appleJson(statusResponse([item()])));
    expect(await refreshFromApple(db(), null, OWNER)).toEqual({ outcome: "unavailable" });
    expect(apple.calls).toEqual([]);
  });

  it("an account with no rows: refreshed, Apple not called", async () => {
    const apple = stubApple(() => appleJson(statusResponse([item()])));
    expect(await refreshFromApple(db(), config(), OTHER)).toEqual({ outcome: "refreshed" });
    expect(apple.calls).toEqual([]);
  });

  it("reads and writes only the given user's rows, and never inserts one", async () => {
    await linkRow({ userId: OTHER });
    await linkRow({ originalTransactionId: SECOND });
    const apple = stubApple(() => appleJson(statusResponse([item({ status: 5, revokedAt: Date.now() }), item({ originalTransactionId: SECOND }), item({ originalTransactionId: UNKNOWN })])));
    expect(await refreshFromApple(db(), config(), OWNER)).toEqual({ outcome: "refreshed" });
    expect(apple.calls.map((call) => call.transactionId)).toEqual([SECOND]);
    expect(await rowOf(ORIGINAL)).toMatchObject({ userId: OTHER, state: "active" });
    expect(await rowOf(UNKNOWN)).toBeUndefined();
    expect(await rows()).toHaveLength(2);
  });

  it(`stops after ${MAX_LOOKUPS_PER_REFRESH} requests and says unavailable`, async () => {
    for (let i = 0; i < MAX_LOOKUPS_PER_REFRESH + 2; i++) await linkRow({ originalTransactionId: `20000003100000${10 + i}` });
    const apple = stubApple((_environment, call) => appleJson(statusResponse([item({ originalTransactionId: call.transactionId })])));
    expect(await refreshFromApple(db(), config(), OWNER)).toEqual({ outcome: "unavailable" });
    expect(apple.calls).toHaveLength(MAX_LOOKUPS_PER_REFRESH);
  });

  it("a storage failure: unavailable, never thrown", async () => {
    await linkRow();
    stubApple(() => appleJson(statusResponse([item({ status: 2 })])));
    expect(await refreshFromApple(drizzle(brokenDb(/^update/i)), config(), OWNER)).toEqual({ outcome: "unavailable" });
    expect(await refreshFromApple(drizzle(brokenDb(/select/i)), config(), OWNER)).toEqual({ outcome: "unavailable" });
  });
});

// ───────────────────────── the record: confirmation time, update-only re-checks ─────────────────────────

describe("the record's confirmation time", () => {
  const NOW = Date.now();
  const facts = (extra: Partial<VerifiedSubscriptionFacts> = {}): VerifiedSubscriptionFacts => ({
    originalTransactionId: ORIGINAL,
    productId: SUBSCRIPTION_PRODUCT_ID,
    environment: "Production",
    state: "active",
    expiresAt: NOW + DAY,
    revokedAt: null,
    signedAt: NOW - HOUR,
    ...extra,
  });

  it("the link's record sets it on insert, on a newer answer and on a stale one; never on another account's row", async () => {
    expect(await recordVerifiedSubscription(db(), OWNER, facts(), NOW)).toEqual({ outcome: "stored" });
    expect(await rowOf(ORIGINAL)).toMatchObject({ confirmedAt: NOW, updatedAt: NOW });
    expect(await recordVerifiedSubscription(db(), OWNER, facts({ signedAt: NOW - 1000 }), NOW + 10)).toEqual({ outcome: "stored" });
    expect(await rowOf(ORIGINAL)).toMatchObject({ confirmedAt: NOW + 10, updatedAt: NOW + 10 });
    expect(await recordVerifiedSubscription(db(), OWNER, facts({ signedAt: NOW - 1000 }), NOW + 20)).toEqual({ outcome: "stale" });
    expect(await rowOf(ORIGINAL)).toMatchObject({ confirmedAt: NOW + 20, updatedAt: NOW + 10 });
    expect(await recordVerifiedSubscription(db(), OTHER, facts({ signedAt: NOW }), NOW + 30)).toEqual({ outcome: "other_account" });
    expect(await rowOf(ORIGINAL)).toMatchObject({ userId: OWNER, confirmedAt: NOW + 20 });
  });

  it("a re-check never inserts and never moves a row to another account", async () => {
    expect(await recordRecheckedSubscription(db(), OWNER, facts(), NOW)).toEqual({ outcome: "gone" });
    expect(await rows()).toEqual([]);
    await linkRow({ userId: OTHER });
    expect(await recordRecheckedSubscription(db(), OWNER, facts({ signedAt: NOW, state: "revoked", revokedAt: NOW }), NOW)).toEqual({ outcome: "gone" });
    expect(await rowOf(ORIGINAL)).toMatchObject({ userId: OTHER, state: "active" });
  });

  it("a re-check keeps the record's ordering: a late 'active' cannot undo a revocation, and a tie fails closed", async () => {
    await linkRow({ state: "revoked", revokedAt: NOW - 1000, signedAt: NOW - 1000 });
    expect(await recordRecheckedSubscription(db(), OWNER, facts({ signedAt: NOW - HOUR }), NOW)).toEqual({ outcome: "stale" });
    expect(await rowOf(ORIGINAL)).toMatchObject({ state: "revoked", confirmedAt: NOW });
    expect(await recordRecheckedSubscription(db(), OWNER, facts({ signedAt: NOW - 1000 }), NOW + 5)).toEqual({ outcome: "stale" });
    expect(await rowOf(ORIGINAL)).toMatchObject({ state: "revoked" });
    // A tie between two closed states keeps the revocation.
    expect(await recordRecheckedSubscription(db(), OWNER, facts({ signedAt: NOW - 1000, state: "upgraded" }), NOW + 6)).toEqual({ outcome: "stale" });
    expect(await rowOf(ORIGINAL)).toMatchObject({ state: "revoked", revokedAt: NOW - 1000 });
  });

  it("'upgraded' is never active, and the link's answer words do not include it", async () => {
    await linkRow({ state: "upgraded" });
    expect(await activeEntitlement(db(), OWNER, NOW)).toEqual({ status: "inactive" });
    const spec = app.getOpenAPIDocument({ openapi: "3.0.3", info: { title: "t", version: "1" } });
    expect(JSON.stringify(spec)).not.toContain('"upgraded"');
  });
});

// ───────────────────────── task 227's review, applied here ─────────────────────────

describe("task 227's review: an answer that disagrees with itself fails closed", () => {
  it("the reviewer's case: status active, the pre-revocation transaction and renewal info signed later do not undo a stored refund (re-check)", async () => {
    const now = Date.now();
    const stored = await linkRow({ productId: AI_SUBSCRIPTION_PRODUCT_ID, state: "revoked", revokedAt: now - 2 * HOUR, signedAt: now - 2 * HOUR });
    stubApple(() => appleJson(statusResponse([item({ productId: AI_SUBSCRIPTION_PRODUCT_ID, status: 1, signedAt: now - 3 * HOUR, renewalSignedAt: now - 60_000 })])));
    await expectReceived(await notify());
    const row = await rowOf(ORIGINAL);
    expect({ ...row, confirmedAt: 0 }).toEqual({ ...stored, confirmedAt: 0 });
    expect(await activeEntitlement(db(), OWNER, now)).toEqual({ status: "inactive" });
  });

  it("the reviewer's case through the link route: the stored refund stays", async () => {
    const { bearer, userId } = await signInAs("002280.review.0001");
    const now = Date.now();
    const link = () =>
      app.request(
        `${BASE}/v1/subscription/link`,
        { method: "POST", headers: { "content-type": "application/json", authorization: `Bearer ${bearer}` }, body: JSON.stringify({ transactionId: ORIGINAL, appAccountToken: TOKEN }) },
        bindings(),
      );
    let answer = statusResponse([item({ productId: AI_SUBSCRIPTION_PRODUCT_ID, status: 5, revokedAt: now - 2 * HOUR, signedAt: now - 2 * HOUR })]);
    stubApple(() => appleJson(answer));
    expect(await (await link()).json()).toMatchObject({ state: "revoked", active: false });
    answer = statusResponse([item({ productId: AI_SUBSCRIPTION_PRODUCT_ID, status: 1, signedAt: now - 3 * HOUR, renewalSignedAt: now - 60_000 })]);
    expect(await (await link()).json()).toMatchObject({ state: "revoked", active: false });
    expect(await activeEntitlement(db(), userId, now)).toEqual({ status: "inactive" });
  });

  it("a refund reversed (Apple re-signs the transaction without the revocation) does reopen the row", async () => {
    const now = Date.now();
    await linkRow({ state: "revoked", revokedAt: now - 2 * HOUR, signedAt: now - 2 * HOUR });
    stubApple(() => appleJson(statusResponse([item({ status: 1, signedAt: now - 60_000 })])));
    await expectReceived(await notify({ signedPayload: signedPayload({ type: "REFUND_REVERSED" }) }));
    expect(await rowOf(ORIGINAL)).toMatchObject({ state: "active", revokedAt: null });
  });

  it("a transaction carrying a revocation is recorded as revoked whatever status Apple gives with it", async () => {
    await linkRow();
    stubApple(() => appleJson(statusResponse([item({ status: 1, revokedAt: Date.now() - 1000 })])));
    await expectReceived(await notify());
    expect(await rowOf(ORIGINAL)).toMatchObject({ state: "revoked" });
  });

  it("a billing recovery that re-signs only the renewal info still reopens a row that was not revoked", async () => {
    const now = Date.now();
    await linkRow({ state: "billing_retry", signedAt: now - 2 * DAY });
    stubApple(() => appleJson(statusResponse([item({ status: 1, signedAt: now - 2 * DAY, renewalSignedAt: now - 60_000 })])));
    await expectReceived(await notify());
    expect(await rowOf(ORIGINAL)).toMatchObject({ state: "active" });
  });
});

describe("task 227's review: isUpgraded present and not false counts as upgraded", () => {
  for (const value of [true, "true", 1, "false", null, {}]) {
    it(`isUpgraded ${JSON.stringify(value)}: a re-check records the row as upgraded`, async () => {
      await linkRow();
      stubApple(() => appleJson(statusResponse([item({ isUpgraded: value })])));
      await expectReceived(await notify());
      expect(await rowOf(ORIGINAL)).toMatchObject({ state: "upgraded" });
      expect(await activeEntitlement(db(), OWNER, Date.now())).toEqual({ status: "inactive" });
    });
  }

  it("isUpgraded false is not upgraded", async () => {
    await linkRow();
    stubApple(() => appleJson(statusResponse([item({ isUpgraded: false })])));
    await expectReceived(await notify());
    expect(await rowOf(ORIGINAL)).toMatchObject({ state: "active" });
  });

  it('the link route does not link a transaction whose isUpgraded is the string "true"', async () => {
    const { bearer } = await signInAs("002280.upgraded.0001");
    stubApple(() => appleJson(statusResponse([item({ isUpgraded: "true" })])));
    const response = await app.request(
      `${BASE}/v1/subscription/link`,
      { method: "POST", headers: { "content-type": "application/json", authorization: `Bearer ${bearer}` }, body: JSON.stringify({ transactionId: ORIGINAL, appAccountToken: TOKEN }) },
      bindings(),
    );
    expect(response.status).toBe(422);
    expect(await rows()).toEqual([]);
  });
});

describe("task 227's review: a per-account limit on calls to Apple", () => {
  const linkAs = (bearer: string) =>
    app.request(
      `${BASE}/v1/subscription/link`,
      { method: "POST", headers: { "content-type": "application/json", authorization: `Bearer ${bearer}` }, body: JSON.stringify({ transactionId: ORIGINAL, appAccountToken: TOKEN }) },
      bindings(),
    );

  it("the link route counts each call by account and refuses past the limit with the fixed 429, before Apple", async () => {
    const { bearer, userId } = await signInAs("002280.peruser.0001");
    const apple = stubApple(() => appleJson(statusResponse([item()])));
    expect((await linkAs(bearer)).status).toBe(200);
    expect(perUser.keys).toEqual([`user:${userId}`]);
    perUser.mode = "refuse";
    const refused = await linkAs(bearer);
    expect(refused.status).toBe(429);
    expect(refused.headers.get("retry-after")).toBe("60");
    expect(refused.headers.get("cache-control")).toBe("no-store");
    expect(await refused.json()).toEqual(RATE_LIMITED);
    expect(apple.calls).toHaveLength(1);
  });

  it("refreshFromApple with the limiter counts each request to Apple by account and stops as unavailable past it", async () => {
    const stored = await linkRow({ state: "expired", expiresAt: Date.now() - HOUR });
    const apple = stubApple(() => appleJson(statusResponse([item()])));
    perUser.mode = "refuse";
    expect(await refreshFromApple(db(), config(), OWNER, Date.now(), { limiter: perUser })).toEqual({ outcome: "unavailable" });
    expect(perUser.keys).toEqual([`user:${OWNER}`]);
    expect(apple.calls).toEqual([]);
    expect(await rows()).toEqual([stored]);
    perUser.mode = "allow";
    expect(await refreshFromApple(db(), config(), OWNER, Date.now(), { limiter: perUser })).toEqual({ outcome: "refreshed" });
    expect(apple.calls).toHaveLength(1);
  });

  it("notifications do not spend an account's budget (a forger who knows its IDs cannot block its re-checks)", async () => {
    await linkRow();
    stubApple(() => appleJson(statusResponse([item()])));
    await expectReceived(await notify());
    expect(perUser.keys).toEqual([]);
  });
});

describe("an older answer more closed than an active row does not confirm it", () => {
  const cases: [string, Item][] = [
    ["revoked", { status: 5, revokedAt: Date.now() - 3 * HOUR }],
    ["expired", { status: 2 }],
    ["the base product", {}],
    ["upgraded", { isUpgraded: true }],
  ];
  for (const [name, spec] of cases) {
    it(`Apple answers ${name}, signed before the stored active AI row: 503, the row and its confirmation time unchanged; refresh unavailable`, async () => {
      const now = Date.now();
      const stored = await linkRow({ productId: AI_SUBSCRIPTION_PRODUCT_ID, signedAt: now - HOUR, confirmedAt: now - 2 * HOUR });
      stubApple(() => appleJson(statusResponse([item({ productId: name === "the base product" ? SUBSCRIPTION_PRODUCT_ID : AI_SUBSCRIPTION_PRODUCT_ID, signedAt: now - 2 * HOUR, ...spec })])));
      await expectUnavailable(await notify());
      expect(await rows()).toEqual([stored]);
      expect(await refreshFromApple(db(), config(), OWNER, now, { confirmedBefore: now - HOUR })).toEqual({ outcome: "unavailable" });
      expect(await rows()).toEqual([stored]);
    });
  }

  it("an older answer that agrees with the active row confirms it", async () => {
    const now = Date.now();
    await linkRow({ productId: AI_SUBSCRIPTION_PRODUCT_ID, signedAt: now - HOUR, confirmedAt: now - 2 * HOUR });
    stubApple(() => appleJson(statusResponse([item({ productId: AI_SUBSCRIPTION_PRODUCT_ID, signedAt: now - 2 * HOUR })])));
    expect(await refreshFromApple(db(), config(), OWNER, now)).toEqual({ outcome: "refreshed" });
    expect(await rowOf(ORIGINAL)).toMatchObject({ signedAt: now - HOUR, confirmedAt: now });
  });

  it("an older answer about a row that already grants nothing confirms it (nothing to vouch for)", async () => {
    const now = Date.now();
    await linkRow({ state: "expired", expiresAt: now - DAY, signedAt: now - HOUR, confirmedAt: now - 2 * HOUR });
    stubApple(() => appleJson(statusResponse([item({ signedAt: now - 2 * HOUR })])));
    expect(await refreshFromApple(db(), config(), OWNER, now)).toEqual({ outcome: "refreshed" });
    expect(await rowOf(ORIGINAL)).toMatchObject({ state: "expired", confirmedAt: now });
  });

  it("the link's record: a stale, more closed answer stays stale and leaves the confirmation time", async () => {
    const now = Date.now();
    await linkRow({ productId: AI_SUBSCRIPTION_PRODUCT_ID, signedAt: now - HOUR, confirmedAt: now - 2 * HOUR });
    const older: VerifiedSubscriptionFacts = {
      originalTransactionId: ORIGINAL,
      productId: AI_SUBSCRIPTION_PRODUCT_ID,
      environment: "Production",
      state: "revoked",
      expiresAt: now + DAY,
      revokedAt: now - 3 * HOUR,
      signedAt: now - 2 * HOUR,
    };
    expect(await recordVerifiedSubscription(db(), OWNER, older, now)).toEqual({ outcome: "stale" });
    expect(await rowOf(ORIGINAL)).toMatchObject({ state: "active", confirmedAt: now - 2 * HOUR });
    expect(await recordRecheckedSubscription(db(), OWNER, older, now)).toEqual({ outcome: "unconfirmed" });
    expect(await recordVerifiedSubscription(db(), OTHER, older, now)).toEqual({ outcome: "other_account" });
  });
});

describe("task 228's review, second round: fail closed", () => {
  for (const [name, expiresAt] of [
    ["a past expiry", Date.now() - HOUR],
    ["no expiry", null],
  ] as const) {
    it(`an older "active" answer with ${name} does not confirm an active row (the reviewer's case)`, async () => {
      const now = Date.now();
      const stored = await linkRow({ productId: AI_SUBSCRIPTION_PRODUCT_ID, expiresAt: now + 30 * DAY, signedAt: now - HOUR, confirmedAt: now - 2 * HOUR });
      stubApple(() => appleJson(statusResponse([item({ productId: AI_SUBSCRIPTION_PRODUCT_ID, status: 1, expiresAt, signedAt: now - 2 * HOUR })])));
      expect(await refreshFromApple(db(), config(), OWNER, now, { confirmedBefore: now - HOUR })).toEqual({ outcome: "unavailable" });
      expect(await rows()).toEqual([stored]);
      await expectUnavailable(await notify());
      expect(await rows()).toEqual([stored]);
    });
  }

  it("an older active answer that would itself grant access still confirms the active row", async () => {
    const now = Date.now();
    await linkRow({ productId: AI_SUBSCRIPTION_PRODUCT_ID, expiresAt: now + 30 * DAY, signedAt: now - HOUR, confirmedAt: now - 2 * HOUR });
    stubApple(() => appleJson(statusResponse([item({ productId: AI_SUBSCRIPTION_PRODUCT_ID, expiresAt: now + DAY, signedAt: now - 2 * HOUR })])));
    expect(await refreshFromApple(db(), config(), OWNER, now)).toEqual({ outcome: "refreshed" });
    expect(await rowOf(ORIGINAL)).toMatchObject({ expiresAt: now + 30 * DAY, confirmedAt: now });
  });

  it("an answer listing one subscription twice (active signed later, then revoked signed earlier) is unreadable: nothing confirmed, nothing written", async () => {
    const now = Date.now();
    const stored = await linkRow({ productId: AI_SUBSCRIPTION_PRODUCT_ID, signedAt: now - 3 * HOUR, confirmedAt: now - 2 * HOUR });
    const twice = statusResponse([
      item({ productId: AI_SUBSCRIPTION_PRODUCT_ID, signedAt: now - 60_000 }),
      item({ productId: AI_SUBSCRIPTION_PRODUCT_ID, status: 5, revokedAt: now - 2 * HOUR, signedAt: now - 2 * HOUR }),
    ]);
    stubApple(() => appleJson(twice));
    expect(await refreshFromApple(db(), config(), OWNER, now)).toEqual({ outcome: "unavailable" });
    expect(await rows()).toEqual([stored]);
    await expectUnavailable(await notify());
    expect(await rows()).toEqual([stored]);
    // The link route refuses it the same way: nothing written.
    const { bearer } = await signInAs("apple-sub-228-twice");
    stubApple(() => appleJson(twice));
    const linked = await app.request(
      `${BASE}/v1/subscription/link`,
      { method: "POST", headers: { "content-type": "application/json", authorization: `Bearer ${bearer}` }, body: JSON.stringify({ transactionId: ORIGINAL, appAccountToken: TOKEN }) },
      bindings(),
    );
    expect(linked.status).toBe(503);
    expect(await rows()).toEqual([stored]);
  });

  it("a status-5 answer with no revocation date at an equal signedAt closes a non-active row, so a later renewal-only bump cannot reopen it", async () => {
    const now = Date.now();
    const signedAt = now - HOUR;
    await linkRow({ state: "billing_retry", expiresAt: now + DAY, signedAt });
    const revoked: VerifiedSubscriptionFacts = {
      originalTransactionId: ORIGINAL,
      productId: SUBSCRIPTION_PRODUCT_ID,
      environment: "Production",
      state: "revoked",
      expiresAt: now + DAY,
      revokedAt: null,
      signedAt,
    };
    expect(await recordRecheckedSubscription(db(), OWNER, revoked, now)).toEqual({ outcome: "stored" });
    expect(await rowOf(ORIGINAL)).toMatchObject({ state: "revoked" });
    // An identical retry changes nothing.
    expect(await recordRecheckedSubscription(db(), OWNER, revoked, now)).toEqual({ outcome: "stale" });
    // Renewal info re-signed later over the same, older transaction does not reopen it.
    const bump: VerifiedSubscriptionFacts = { ...revoked, state: "active", signedAt: now - 30 * 60_000, transactionSignedAt: signedAt };
    await recordRecheckedSubscription(db(), OWNER, bump, now);
    expect(await rowOf(ORIGINAL)).toMatchObject({ state: "revoked" });
    expect(await activeEntitlement(db(), OWNER, now)).toEqual({ status: "inactive" });
  });
});
