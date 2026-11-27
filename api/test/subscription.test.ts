import { applyD1Migrations } from "cloudflare:test";
import { env } from "cloudflare:workers";
import { eq } from "drizzle-orm";
import { drizzle } from "drizzle-orm/d1";
import { Hono } from "hono";
import { afterEach, beforeAll, beforeEach, describe, expect, it, vi } from "vitest";
import { app } from "../src/app.ts";
import { account, entitlements, session, user, verification } from "../src/db/schema.ts";
import { APPSTORE_HOSTS, appStoreDeadline, APPSTORE_TIMEOUT_MS, TRANSACTION_ID_NOT_FOUND } from "../src/lib/appstore.ts";
import {
  AI_PLAN_REQUIRED,
  AI_SUBSCRIPTION_PRODUCT_ID,
  SUBSCRIPTION_PRODUCT_ID,
  SUBSCRIPTION_REQUIRED,
  activeEntitlement,
  requireAiEntitlement,
  requireEntitlement,
} from "../src/lib/entitlements.ts";
import { requireSession, type SessionVariables } from "../src/lib/session.ts";
import { signInAs } from "./apple-sign-in.ts";
import { startWorker } from "./start-worker.ts";

startWorker();

// POST /v1/subscription/link and the App Store Server API client (task 227).
// Apple is a stubbed fetch throughout: it checks the request token (ES256,
// signed with a P-256 key made here, the claims Apple's page names) and
// answers with StatusResponse bodies built here. THE HARD RULE: only an
// active subscription grants anything, AI search needs the AI tier, and
// anything that cannot be checked writes nothing.

const BASE = "https://api.seasign.app";
const BUNDLE_ID = "technology.artisan.seasign";
const KEY_ID = "TESTKEY227";
const ISSUER_ID = "57246542-96fe-1a63-e053-0824d011072a";
const DAY = 86_400_000;
const HOUR = 3_600_000;
const TX = "2000000123456789";
const ORIGINAL = "2000000100000001";
const TOKEN = "7d3c1f0a-2b4e-4c6d-8e9f-0a1b2c3d4e5f";
const OTHER_TOKEN = "11111111-2222-4333-8444-555555555555";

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

/** The environment with the App Store secrets set (or some left out). */
function bindings(extra: Partial<CloudflareBindings> = {}): CloudflareBindings {
  return { ...env, APPSTORE_KEY: pem, APPSTORE_KEY_ID: KEY_ID, APPSTORE_ISSUER_ID: ISSUER_ID, ...extra } as unknown as CloudflareBindings;
}

// ───────────────────────── Apple, stubbed ─────────────────────────

/** A compact JWS with Apple's shape; the signature is not checked by the Worker (it trusts Apple's host over TLS). */
const jws = (payload: Record<string, unknown>) => `${toBase64url(JSON.stringify({ alg: "ES256", x5c: ["MIIB"] }))}.${toBase64url(JSON.stringify(payload))}.c2lnbmF0dXJl`;

type Item = {
  originalTransactionId?: string;
  status?: number;
  productId?: string;
  token?: string | null;
  bundleId?: string;
  environment?: "Production" | "Sandbox";
  expiresAt?: number | null;
  revokedAt?: number;
  signedAt?: number;
  renewalSignedAt?: number;
  isUpgraded?: boolean;
  transactionId?: string;
};

/** One lastTransactions item. Defaults: active base subscription with our token, a month left, signed a minute ago. */
function item(spec: Item = {}) {
  const now = Date.now();
  const originalTransactionId = spec.originalTransactionId ?? ORIGINAL;
  const environment = spec.environment ?? "Production";
  const transaction: Record<string, unknown> = {
    transactionId: spec.transactionId ?? TX,
    originalTransactionId,
    bundleId: spec.bundleId ?? BUNDLE_ID,
    productId: spec.productId ?? SUBSCRIPTION_PRODUCT_ID,
    subscriptionGroupIdentifier: "21000001",
    purchaseDate: now - DAY,
    originalPurchaseDate: now - 40 * DAY,
    expiresDate: spec.expiresAt === undefined ? now + 30 * DAY : spec.expiresAt,
    type: "Auto-Renewable Subscription",
    inAppOwnershipType: "PURCHASED",
    signedDate: spec.signedAt ?? now - 60_000,
    environment,
    transactionReason: "PURCHASE",
    storefront: "USA",
    price: 2990,
    currency: "USD",
  };
  if (spec.token !== null) transaction.appAccountToken = spec.token ?? TOKEN;
  if (spec.revokedAt !== undefined) transaction.revocationDate = spec.revokedAt;
  if (spec.isUpgraded) transaction.isUpgraded = true;
  const renewal = {
    originalTransactionId,
    autoRenewProductId: spec.productId ?? SUBSCRIPTION_PRODUCT_ID,
    productId: spec.productId ?? SUBSCRIPTION_PRODUCT_ID,
    autoRenewStatus: 1,
    signedDate: spec.renewalSignedAt ?? spec.signedAt ?? now - 60_000,
    environment,
  };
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

type AppleCall = { environment: "Production" | "Sandbox" | "other"; transactionId: string; authorization: string | null };

/**
 * Stubs fetch as Apple. `answer` is called per request with the host's
 * environment. Every request's token is verified: ES256 with the test key,
 * kid, typ, iss, aud, bid, and exp at most an hour after iat.
 */
function stubApple(answer: (environment: "Production" | "Sandbox", call: AppleCall) => Response | Promise<Response>) {
  const calls: AppleCall[] = [];
  const problems: string[] = [];
  const spy = vi.spyOn(globalThis, "fetch").mockImplementation(async (input, init) => {
    const request = new Request(input as RequestInfo, init);
    const url = new URL(request.url);
    const environment = url.origin === APPSTORE_HOSTS.Production ? "Production" : url.origin === APPSTORE_HOSTS.Sandbox ? "Sandbox" : "other";
    const match = /^\/inApps\/v1\/subscriptions\/([^/]+)$/.exec(url.pathname);
    const authorization = request.headers.get("authorization");
    const call = { environment, transactionId: match?.[1] ?? "", authorization } as AppleCall;
    calls.push(call);
    if (environment === "other" || !match || request.method !== "GET") {
      problems.push(`unexpected request ${request.method} ${url.origin}${url.pathname}`);
      return new Response("unexpected", { status: 500 });
    }
    const problem = await checkToken(authorization);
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
  if (header.alg !== "ES256" || header.kid !== KEY_ID || header.typ !== "JWT") return `bad header ${JSON.stringify(header)}`;
  if (claims.iss !== ISSUER_ID || claims.aud !== "appstoreconnect-v1" || claims.bid !== BUNDLE_ID) return `bad claims ${JSON.stringify(claims)}`;
  const iat = claims.iat as number;
  const exp = claims.exp as number;
  const nowS = Date.now() / 1000;
  if (!Number.isInteger(iat) || !Number.isInteger(exp) || exp <= iat || exp - iat > 3600 || Math.abs(iat - nowS) > 60) return `bad times ${JSON.stringify(claims)}`;
  const ok = await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, publicKey, fromBase64url(s), new TextEncoder().encode(`${h}.${p}`));
  return ok ? null : "bad signature";
}

// ───────────────────────── calling the route ─────────────────────────

function link(bearer: string | null, body: unknown = { transactionId: TX, appAccountToken: TOKEN }, envBindings = bindings(), headers: Record<string, string> = {}) {
  const sent: Record<string, string> = { "content-type": "application/json", ...headers };
  if (bearer) sent.authorization = `Bearer ${bearer}`;
  return app.request(`${BASE}/v1/subscription/link`, { method: "POST", headers: sent, body: typeof body === "string" ? body : JSON.stringify(body) }, envBindings);
}

const rows = () => db().select().from(entitlements);

/** Puts the real fetch back mid-test, leaving the console capture in place (so later calls are still checked for secrets). */
const restoreFetch = () => (globalThis.fetch as unknown as { mockRestore?: () => void }).mockRestore?.();

/** Probe routes behind the two gates, present only in this file. */
const gates = new Hono<{ Bindings: CloudflareBindings; Variables: SessionVariables }>();
gates.post("/v1/base-probe", requireSession, requireEntitlement, (c) => c.json({ ok: true }));
gates.post("/v1/ai-probe", requireSession, requireAiEntitlement, (c) => c.json({ ok: true }));
const probe = (path: "/v1/base-probe" | "/v1/ai-probe", bearer: string) =>
  gates.request(`${BASE}${path}`, { method: "POST", headers: { authorization: `Bearer ${bearer}` } }, env as unknown as CloudflareBindings);

// ───────────────────────── log capture: nothing secret in any line ─────────────────────────

let logLines: string[] = [];

beforeEach(async () => {
  await db().delete(entitlements);
  await db().delete(verification);
  await db().delete(session);
  await db().delete(account);
  await db().delete(user);
  appStoreDeadline.ms = APPSTORE_TIMEOUT_MS;
  logLines = [];
  for (const level of ["log", "info", "warn", "error", "debug"] as const) {
    vi.spyOn(console, level).mockImplementation((...args: unknown[]) => {
      logLines.push(args.map((arg) => (arg instanceof Error ? `${arg.message} ${arg.stack ?? ""}` : typeof arg === "string" ? arg : JSON.stringify(arg))).join(" "));
    });
  }
});

/** Strings that must never reach a log line. */
const SECRETS = () => [TX, ORIGINAL, "2000000200000002", TOKEN, OTHER_TOKEN, TOKEN.toUpperCase(), KEY_ID, ISSUER_ID, pem.split("\n")[1]!.slice(0, 40), "Bearer ey"];

afterEach(() => {
  const text = logLines.join("\n");
  for (const secret of SECRETS()) expect(text, `a log line carried ${secret}`).not.toContain(secret);
  expect(text).not.toMatch(/eyJ[A-Za-z0-9_-]{10,}/);
  vi.restoreAllMocks();
});

// ───────────────────────── the states Apple reports ─────────────────────────

describe("POST /v1/subscription/link: Apple's states", () => {
  it("links an active base subscription: stored from Apple's answer, base gate passes, AI gate refuses", async () => {
    const { bearer, userId } = await signInAs("002270.base.0001");
    const apple = stubApple(() => appleJson(statusResponse([item()])));
    const response = await link(bearer);
    expect(apple.problems).toEqual([]);
    expect(response.status).toBe(200);
    expect(response.headers.get("cache-control")).toBe("no-store");
    const body = (await response.json()) as Record<string, unknown>;
    expect(body).toMatchObject({ linked: true, active: true, tier: "base", state: "active", environment: "Production" });
    expect(apple.calls.map((call) => [call.environment, call.transactionId])).toEqual([["Production", TX]]);
    const stored = await rows();
    expect(stored).toHaveLength(1);
    expect(stored[0]).toMatchObject({ originalTransactionId: ORIGINAL, userId, productId: SUBSCRIPTION_PRODUCT_ID, environment: "Production", state: "active", revokedAt: null });
    restoreFetch();
    expect((await probe("/v1/base-probe", bearer)).status).toBe(200);
    const ai = await probe("/v1/ai-probe", bearer);
    expect(ai.status).toBe(403);
    expect(await ai.json()).toEqual(AI_PLAN_REQUIRED);
  });

  it("links an active AI subscription: tier ai, both gates pass", async () => {
    const { bearer, userId } = await signInAs("002270.ai.0001");
    stubApple(() => appleJson(statusResponse([item({ productId: AI_SUBSCRIPTION_PRODUCT_ID })])));
    const response = await link(bearer);
    expect(response.status).toBe(200);
    expect(await response.json()).toMatchObject({ active: true, tier: "ai", state: "active" });
    const check = await activeEntitlement(db(), userId, Date.now());
    expect(check).toMatchObject({ status: "active", tier: "ai" });
    restoreFetch();
    expect((await probe("/v1/base-probe", bearer)).status).toBe(200);
    expect((await probe("/v1/ai-probe", bearer)).status).toBe(200);
  });

  const lapsed: [string, Item, string][] = [
    ["expired", { status: 2, expiresAt: Date.now() - DAY }, "expired"],
    ["in billing retry", { status: 3, expiresAt: Date.now() - HOUR }, "billing_retry"],
    ["in the billing grace period", { status: 4, expiresAt: Date.now() - HOUR }, "grace_period"],
    ["in the billing grace period, even with an expiry still ahead", { status: 4, productId: AI_SUBSCRIPTION_PRODUCT_ID }, "grace_period"],
    ["revoked (refunded)", { status: 5, revokedAt: Date.now() - HOUR }, "revoked"],
    ["revoked, even with an expiry still ahead", { status: 5, revokedAt: Date.now() - HOUR, productId: AI_SUBSCRIPTION_PRODUCT_ID }, "revoked"],
  ];
  for (const [name, spec, state] of lapsed) {
    it(`links a subscription that is ${name}, stores it, and grants nothing`, async () => {
      const { bearer, userId } = await signInAs(`002270.lapsed.${state}`);
      stubApple(() => appleJson(statusResponse([item(spec)])));
      const response = await link(bearer);
      expect(response.status).toBe(200);
      expect(await response.json()).toMatchObject({ linked: true, active: false, state });
      const stored = await rows();
      expect(stored).toHaveLength(1);
      expect(stored[0]).toMatchObject({ userId, state });
      expect(await activeEntitlement(db(), userId, Date.now())).toEqual({ status: "inactive" });
      restoreFetch();
      const base = await probe("/v1/base-probe", bearer);
      expect(base.status).toBe(403);
      expect(await base.json()).toEqual(SUBSCRIPTION_REQUIRED);
      const ai = await probe("/v1/ai-probe", bearer);
      expect(ai.status).toBe(403);
      expect(await ai.json()).toEqual(SUBSCRIPTION_REQUIRED);
    });
  }

  it("treats an active status whose expiry has passed as not active", async () => {
    const { bearer } = await signInAs("002270.stale.0001");
    stubApple(() => appleJson(statusResponse([item({ status: 1, expiresAt: Date.now() - 1000, productId: AI_SUBSCRIPTION_PRODUCT_ID })])));
    const response = await link(bearer);
    expect(await response.json()).toMatchObject({ active: false, state: "active", tier: "ai" });
    restoreFetch();
    expect((await probe("/v1/ai-probe", bearer)).status).toBe(403);
  });

  it("links a sandbox subscription the same way and keeps its environment: production says not found, the sandbox has it", async () => {
    const { bearer, userId } = await signInAs("002270.sandbox.0001");
    const apple = stubApple((environment) =>
      environment === "Production" ? notFoundHere() : appleJson(statusResponse([item({ environment: "Sandbox", productId: AI_SUBSCRIPTION_PRODUCT_ID })], { environment: "Sandbox" })),
    );
    const response = await link(bearer);
    expect(apple.problems).toEqual([]);
    expect(apple.calls.map((call) => call.environment)).toEqual(["Production", "Sandbox"]);
    expect(apple.calls.every((call) => call.transactionId === TX)).toBe(true);
    expect(response.status).toBe(200);
    expect(await response.json()).toMatchObject({ active: true, tier: "ai", environment: "Sandbox" });
    expect((await rows())[0]).toMatchObject({ userId, environment: "Sandbox" });
    restoreFetch();
    expect((await probe("/v1/ai-probe", bearer)).status).toBe(200);
  });

  it("signs a new token for every request to Apple", async () => {
    const { bearer } = await signInAs("002270.tokens.0001");
    const apple = stubApple((environment) => (environment === "Production" ? notFoundHere() : appleJson(statusResponse([item({ environment: "Sandbox" })], { environment: "Sandbox" }))));
    await link(bearer);
    expect(apple.problems).toEqual([]);
    expect(apple.calls).toHaveLength(2);
    expect(apple.calls.every((call) => call.authorization?.startsWith("Bearer "))).toBe(true);
    expect(apple.calls[0]!.authorization).not.toBe(apple.calls[1]!.authorization);
  });

  it("compares the purchase token without regard to case", async () => {
    const { bearer } = await signInAs("002270.case.0001");
    stubApple(() => appleJson(statusResponse([item({ token: TOKEN })])));
    const response = await link(bearer, { transactionId: TX, appAccountToken: TOKEN.toUpperCase() });
    expect(response.status).toBe(200);
  });
});

// ───────────────────────── refusals: 422, nothing written ─────────────────────────

describe("POST /v1/subscription/link: refusals", () => {
  const NOT_LINKABLE = { error: "not_linkable", message: "This purchase could not be linked to your account" };

  const refused: [string, () => Response][] = [
    ["a token that differs from Apple's", () => appleJson(statusResponse([item({ token: OTHER_TOKEN })]))],
    ["a transaction with no token", () => appleJson(statusResponse([item({ token: null })]))],
    ["another app's bundle ID (in the answer and the transaction)", () => appleJson(statusResponse([item({ bundleId: "com.example.other" })], { bundleId: "com.example.other" }))],
    ["another app's bundle ID in the transaction only", () => appleJson(statusResponse([item({ bundleId: "com.example.other" })]))],
    ["another app's bundle ID in the answer only", () => appleJson(statusResponse([item()], { bundleId: "com.example.other" }))],
    ["a product that is not one of the two", () => appleJson(statusResponse([item({ productId: "technology.artisan.seasign.yearly" })]))],
    ["a transaction Apple marks as upgraded (it grants nothing, even as the only match)", () => appleJson(statusResponse([item({ isUpgraded: true })]))],
    ["no subscriptions at all", () => appleJson(statusResponse([]))],
    [
      "one token on two subscriptions",
      () => appleJson(statusResponse([item(), item({ originalTransactionId: "2000000200000002", productId: AI_SUBSCRIPTION_PRODUCT_ID })])),
    ],
  ];
  for (const [name, answer] of refused) {
    it(`refuses ${name} with the fixed 422 and writes nothing`, async () => {
      const { bearer } = await signInAs("002270.refused.0001");
      const apple = stubApple(answer);
      const response = await link(bearer);
      expect(apple.problems).toEqual([]);
      expect(response.status).toBe(422);
      expect(response.headers.get("cache-control")).toBe("no-store");
      expect(await response.json()).toEqual(NOT_LINKABLE);
      expect(await rows()).toEqual([]);
    });
  }

  it("refuses a transaction neither environment knows, after asking both", async () => {
    const { bearer } = await signInAs("002270.notfound.0001");
    const apple = stubApple(() => notFoundHere());
    const response = await link(bearer);
    expect(apple.calls.map((call) => call.environment)).toEqual(["Production", "Sandbox"]);
    expect(response.status).toBe(422);
    expect(await response.json()).toEqual(NOT_LINKABLE);
    expect(await rows()).toEqual([]);
  });

  it("refuses a transaction ID Apple calls invalid (400, 4000006) without asking the sandbox", async () => {
    const { bearer } = await signInAs("002270.invalid.0001");
    const apple = stubApple(() => appleJson({ errorCode: 4000006, errorMessage: "Invalid transaction id." }, 400));
    const response = await link(bearer);
    expect(apple.calls).toHaveLength(1);
    expect(response.status).toBe(422);
    expect(await rows()).toEqual([]);
  });

  it("answers 409 for a subscription already linked to another account and never moves it", async () => {
    const first = await signInAs("002270.owner.0001");
    const second = await signInAs("002270.thief.0002");
    stubApple(() => appleJson(statusResponse([item({ productId: AI_SUBSCRIPTION_PRODUCT_ID })])));
    expect((await link(first.bearer)).status).toBe(200);
    const response = await link(second.bearer);
    expect(response.status).toBe(409);
    expect(response.headers.get("cache-control")).toBe("no-store");
    expect(await response.json()).toEqual({ error: "already_linked", message: "This subscription belongs to another account" });
    const stored = await rows();
    expect(stored).toHaveLength(1);
    expect(stored[0]!.userId).toBe(first.userId);
    expect(await activeEntitlement(db(), second.userId, Date.now())).toEqual({ status: "inactive" });
    restoreFetch();
    expect((await probe("/v1/ai-probe", second.bearer)).status).toBe(403);
    expect((await probe("/v1/ai-probe", first.bearer)).status).toBe(200);
  });
});

// ───────────────────────── changes over time ─────────────────────────

describe("POST /v1/subscription/link: upgrades, renewals and stale answers", () => {
  it("stores an upgrade from base to AI that keeps the original transaction ID (a later signedDate, the new product)", async () => {
    const { bearer, userId } = await signInAs("002270.upgrade.0001");
    const now = Date.now();
    let answer = statusResponse([item({ signedAt: now - 10 * DAY })]);
    stubApple(() => appleJson(answer));
    expect(await (await link(bearer)).json()).toMatchObject({ tier: "base", active: true });
    // The phone made a new token for the upgrade purchase; Apple's latest transaction carries it.
    answer = statusResponse([item({ productId: AI_SUBSCRIPTION_PRODUCT_ID, token: OTHER_TOKEN, transactionId: "2000000300000003", signedAt: now - 60_000 })]);
    const response = await link(bearer, { transactionId: "2000000300000003", appAccountToken: OTHER_TOKEN });
    expect(response.status).toBe(200);
    expect(await response.json()).toMatchObject({ tier: "ai", active: true });
    const stored = await rows();
    expect(stored).toHaveLength(1);
    expect(stored[0]).toMatchObject({ originalTransactionId: ORIGINAL, userId, productId: AI_SUBSCRIPTION_PRODUCT_ID });
    restoreFetch();
    expect((await probe("/v1/ai-probe", bearer)).status).toBe(200);
  });

  it("stores an upgrade that comes as a second subscription (the old one marked upgraded): the account gets the AI tier", async () => {
    const { bearer, userId } = await signInAs("002270.upgrade.0002");
    const now = Date.now();
    stubApple(() => appleJson(statusResponse([item({ signedAt: now - 10 * DAY })])));
    expect((await link(bearer)).status).toBe(200);
    restoreFetch();
    stubApple(() =>
      appleJson(
        statusResponse([
          item({ isUpgraded: true, signedAt: now - 60_000 }),
          item({ originalTransactionId: "2000000200000002", transactionId: "2000000200000002", productId: AI_SUBSCRIPTION_PRODUCT_ID, token: OTHER_TOKEN, signedAt: now - 60_000 }),
        ]),
      ),
    );
    const response = await link(bearer, { transactionId: "2000000200000002", appAccountToken: OTHER_TOKEN });
    expect(response.status).toBe(200);
    expect(await response.json()).toMatchObject({ tier: "ai", active: true });
    expect(await activeEntitlement(db(), userId, Date.now())).toMatchObject({ status: "active", tier: "ai" });
    // The old token now points only at an upgraded transaction: refused.
    expect((await link(bearer)).status).toBe(422);
  });

  it("stores a renewal after a lapse (expired, then active with a later signedDate)", async () => {
    const { bearer, userId } = await signInAs("002270.renewal.0001");
    const now = Date.now();
    let answer = statusResponse([item({ status: 2, expiresAt: now - 5 * DAY, signedAt: now - 5 * DAY })]);
    stubApple(() => appleJson(answer));
    expect(await (await link(bearer)).json()).toMatchObject({ active: false, state: "expired" });
    restoreFetch();
    expect((await probe("/v1/base-probe", bearer)).status).toBe(403);
    answer = statusResponse([item({ status: 1, expiresAt: now + 30 * DAY, signedAt: now - 60_000 })]);
    stubApple(() => appleJson(answer));
    const response = await link(bearer);
    expect(await response.json()).toMatchObject({ active: true, state: "active" });
    expect((await rows())[0]).toMatchObject({ userId, state: "active", expiresAt: now + 30 * DAY });
    restoreFetch();
    expect((await probe("/v1/base-probe", bearer)).status).toBe(200);
  });

  it("counts a re-signed renewal info as newer (billing recovery may re-sign only it)", async () => {
    const { bearer } = await signInAs("002270.renewal.0002");
    const now = Date.now();
    let answer = statusResponse([item({ status: 3, expiresAt: now - DAY, signedAt: now - 2 * DAY, renewalSignedAt: now - 2 * DAY })]);
    stubApple(() => appleJson(answer));
    expect(await (await link(bearer)).json()).toMatchObject({ state: "billing_retry" });
    answer = statusResponse([item({ status: 1, expiresAt: now + 30 * DAY, signedAt: now - 2 * DAY, renewalSignedAt: now - 60_000 })]);
    expect(await (await link(bearer)).json()).toMatchObject({ state: "active", active: true });
  });

  it("lets a closing answer with the same signedDate win (a tie fails closed)", async () => {
    const { bearer } = await signInAs("002270.tie.0001");
    const signedAt = Date.now() - HOUR;
    let answer = statusResponse([item({ signedAt })]);
    stubApple(() => appleJson(answer));
    expect(await (await link(bearer)).json()).toMatchObject({ active: true });
    answer = statusResponse([item({ status: 5, revokedAt: signedAt, signedAt })]);
    expect(await (await link(bearer)).json()).toMatchObject({ active: false, state: "revoked" });
  });

  it("answers from the stored record when Apple's answer is older than it, never from the older answer", async () => {
    const { bearer } = await signInAs("002270.older.0001");
    const now = Date.now();
    let answer = statusResponse([item({ status: 5, revokedAt: now - HOUR, signedAt: now - HOUR })]);
    stubApple(() => appleJson(answer));
    expect(await (await link(bearer)).json()).toMatchObject({ state: "revoked" });
    answer = statusResponse([item({ status: 1, signedAt: now - 2 * HOUR })]);
    const response = await link(bearer);
    expect(response.status).toBe(200);
    expect(await response.json()).toMatchObject({ active: false, state: "revoked" });
    expect((await rows())[0]).toMatchObject({ state: "revoked" });
  });
});

// ───────────────────────── nothing can be checked: 503, nothing written ─────────────────────────

describe("POST /v1/subscription/link: Apple or the server cannot answer", () => {
  const UNAVAILABLE = { error: "verification_unavailable", message: "The subscription could not be checked with the App Store. Try again later" };

  const failures: [string, (environment: "Production" | "Sandbox") => Response | Promise<Response>, number][] = [
    [
      "Apple unreachable (the error names the URL)",
      () => {
        throw new TypeError(`fetch failed: ${APPSTORE_HOSTS.Production}/inApps/v1/subscriptions/${TX}`);
      },
      1,
    ],
    ["a server error", () => appleJson({ errorCode: 5000000, errorMessage: "An unknown error occurred." }, 500), 1],
    ["a refused key (401)", () => new Response("", { status: 401 }), 1],
    ["a rate limit (429)", () => appleJson({ errorCode: 4290000, errorMessage: "Rate limit exceeded." }, 429), 1],
    ["account not found (404, retryable), which is not the transaction-not-found code", () => appleJson({ errorCode: 4040002 }, 404), 1],
    ["a 404 without a body", () => new Response("", { status: 404 }), 1],
    ["a redirect", () => new Response("", { status: 302, headers: { location: "https://evil.example/" } }), 1],
    ["an answer that is not JSON", () => new Response("<html>", { status: 200 }), 1],
    ["an answer over the size cap", () => new Response("x".repeat(300 * 1024), { status: 200 }), 1],
    ["an answer from the other environment", () => appleJson(statusResponse([item()], { environment: "Sandbox" })), 1],
    ["a transaction from the other environment", () => appleJson(statusResponse([item({ environment: "Sandbox" })])), 1],
    ["an unknown status", () => appleJson(statusResponse([{ ...item(), status: 9 }])), 1],
    ["a transaction payload that is not a JWS", () => appleJson(statusResponse([{ ...item(), signedTransactionInfo: "not-a-jws" }])), 1],
    ["an item whose original transaction ID disagrees with its payload", () => appleJson(statusResponse([{ ...item(), originalTransactionId: "2000000999999999" }])), 1],
    ["a signedDate far ahead of this server's clock", () => appleJson(statusResponse([item({ signedAt: Date.now() + DAY })])), 1],
    ["the sandbox failing after production said not found", (environment) => (environment === "Production" ? notFoundHere() : new Response("", { status: 503 })), 2],
  ];
  for (const [name, answer, calls] of failures) {
    it(`answers 503 for ${name}, and writes nothing`, async () => {
      const { bearer } = await signInAs("002270.unavailable.0001");
      const apple = stubApple(answer);
      const response = await link(bearer);
      expect(response.status).toBe(503);
      expect(response.headers.get("cache-control")).toBe("no-store");
      expect(await response.json()).toEqual(UNAVAILABLE);
      expect(apple.calls).toHaveLength(calls);
      expect(await rows()).toEqual([]);
    });
  }

  it("answers 503 when Apple does not answer in time", async () => {
    const { bearer } = await signInAs("002270.timeout.0001");
    appStoreDeadline.ms = 50;
    // Apple never answers; the pending fetch follows the abort signal, as a real one does.
    let asked = 0;
    vi.spyOn(globalThis, "fetch").mockImplementation((_input, init) => {
      asked += 1;
      const signal = (init as RequestInit | undefined)?.signal;
      return new Promise<Response>((_resolve, reject) => {
        signal?.addEventListener("abort", () => reject(new DOMException("aborted", "AbortError")));
      });
    });
    const response = await link(bearer);
    expect(response.status).toBe(503);
    expect(asked).toBe(1);
    expect(await rows()).toEqual([]);
    expect(logLines.join("\n")).toContain("appstore: lookup failed: timed out");
  });

  for (const missing of ["APPSTORE_KEY", "APPSTORE_KEY_ID", "APPSTORE_ISSUER_ID"] as const) {
    it(`answers 503 without asking Apple when ${missing} is not set`, async () => {
      const { bearer } = await signInAs("002270.nokeys.0001");
      const apple = stubApple(() => appleJson(statusResponse([item()])));
      const response = await link(bearer, undefined, bindings({ [missing]: undefined }));
      expect(response.status).toBe(503);
      expect(await response.json()).toEqual(UNAVAILABLE);
      expect(apple.calls).toEqual([]);
      expect(await rows()).toEqual([]);
    });
  }

  it("answers 503 without asking Apple when the key is not a usable P-256 key", async () => {
    const { bearer } = await signInAs("002270.badkey.0001");
    const apple = stubApple(() => appleJson(statusResponse([item()])));
    const response = await link(bearer, undefined, bindings({ APPSTORE_KEY: "-----BEGIN PRIVATE KEY-----\nAAAA\n-----END PRIVATE KEY-----" }));
    expect(response.status).toBe(503);
    expect(apple.calls).toEqual([]);
  });

  it("answers 503 when storing fails, with nothing written", async () => {
    const { bearer } = await signInAs("002270.d1.0001");
    stubApple(() => appleJson(statusResponse([item()])));
    const real = env.DB;
    const broken = new Proxy(real, {
      get(target, property) {
        if (property === "prepare") {
          return (query: string) => {
            if (/insert into "entitlements"/i.test(query)) throw new Error(`D1_ERROR: simulated failure ${ORIGINAL}`);
            return target.prepare(query);
          };
        }
        const value = Reflect.get(target, property, target);
        return typeof value === "function" ? value.bind(target) : value;
      },
    });
    const response = await link(bearer, undefined, bindings({ DB: broken }));
    expect(response.status).toBe(503);
    expect(await rows()).toEqual([]);
  });
});

// ───────────────────────── the request itself ─────────────────────────

describe("POST /v1/subscription/link: the request", () => {
  it("answers 401 without a session, before Apple is asked", async () => {
    const apple = stubApple(() => appleJson(statusResponse([item()])));
    const response = await link(null);
    expect(response.status).toBe(401);
    expect(response.headers.get("cache-control")).toBe("no-store");
    expect(await response.json()).toEqual({ error: "unauthorized", message: "Sign in again" });
    const forged = await link("not-a-session-token");
    expect(forged.status).toBe(401);
    expect(apple.calls).toEqual([]);
  });

  const bad: [string, unknown][] = [
    ["an empty body", {}],
    ["a transaction ID with letters", { transactionId: "20000abc", appAccountToken: TOKEN }],
    ["a transaction ID that tries a path", { transactionId: "../../v1/notifications", appAccountToken: TOKEN }],
    ["a transaction ID that is too long", { transactionId: "1".repeat(33), appAccountToken: TOKEN }],
    ["a transaction ID as a number", { transactionId: 2000000123456789, appAccountToken: TOKEN }],
    ["a token that is not a UUID", { transactionId: TX, appAccountToken: "not-a-uuid" }],
    ["no token", { transactionId: TX }],
    ["an extra field (the phone does not get to say the product)", { transactionId: TX, appAccountToken: TOKEN, productId: AI_SUBSCRIPTION_PRODUCT_ID }],
    ["a body that is not JSON", "{not json"],
  ];
  for (const [name, body] of bad) {
    it(`answers the fixed 400 for ${name}, before Apple is asked`, async () => {
      const { bearer } = await signInAs("002270.bad.0001");
      const apple = stubApple(() => appleJson(statusResponse([item()])));
      const response = await link(bearer, body);
      expect(response.status).toBe(400);
      expect(response.headers.get("cache-control")).toBe("no-store");
      const text = await response.text();
      expect(JSON.parse(text)).toEqual({ error: "invalid_request", message: "Send a JSON body with transactionId (1 to 32 digits) and appAccountToken (a UUID)" });
      expect(text).not.toContain(TOKEN);
      expect(apple.calls).toEqual([]);
    });
  }

  it("answers the fixed 400 for a body not sent as JSON", async () => {
    const { bearer } = await signInAs("002270.bad.0002");
    const apple = stubApple(() => appleJson(statusResponse([item()])));
    const response = await link(bearer, undefined, bindings(), { "content-type": "text/plain" });
    expect(response.status).toBe(400);
    expect(apple.calls).toEqual([]);
  });

  it("refuses a body over the size cap", async () => {
    const { bearer } = await signInAs("002270.big.0001");
    const apple = stubApple(() => appleJson(statusResponse([item()])));
    const response = await link(bearer, JSON.stringify({ transactionId: TX, appAccountToken: TOKEN, pad: "x".repeat(70 * 1024) }));
    expect(response.status).toBe(400);
    expect(apple.calls).toEqual([]);
  });

  it("reads and writes only the session user's rows: another account's subscription is untouched by a link", async () => {
    const owner = await signInAs("002270.scope.0001");
    const other = await signInAs("002270.scope.0002");
    await db().insert(entitlements).values({
      originalTransactionId: "2000000200000002",
      userId: owner.userId,
      productId: AI_SUBSCRIPTION_PRODUCT_ID,
      environment: "Production",
      state: "active",
      expiresAt: Date.now() + DAY,
      revokedAt: null,
      signedAt: Date.now() - HOUR,
      updatedAt: Date.now() - HOUR,
    });
    stubApple(() => appleJson(statusResponse([item()])));
    expect((await link(other.bearer)).status).toBe(200);
    const all = await rows();
    expect(all).toHaveLength(2);
    expect(all.find((row) => row.originalTransactionId === "2000000200000002")).toMatchObject({ userId: owner.userId, state: "active" });
    expect(await db().select().from(entitlements).where(eq(entitlements.userId, other.userId))).toHaveLength(1);
    expect(await activeEntitlement(db(), other.userId, Date.now())).toMatchObject({ status: "active", tier: "base" });
  });
});
