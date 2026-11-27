// The world the /v1/sync tests run in (task 222): real bearer sessions
// (test/apple-sign-in.ts), entitlement rows written straight into D1, Apple's
// App Store Server API answered by a stubbed fetch that records each call, a
// test-only In-App Purchase key and a fake per-account limiter. Nothing here is
// a real key and nothing leaves the test. (A copy of the few helpers it needs
// from test/discover-world.ts, so the two lanes do not share a file.)
import { applyD1Migrations } from "cloudflare:test";
import { env } from "cloudflare:workers";
import { drizzle } from "drizzle-orm/d1";
import { beforeAll, vi } from "vitest";
import { app } from "../src/app.ts";
import { entitlements, type Entitlement } from "../src/db/schema.ts";
import { APPLE_CHECK_LIMITS } from "../src/lib/apple-recheck.ts";
import { APPSTORE_HOSTS } from "../src/lib/appstore.ts";
import { SUBSCRIPTION_PRODUCT_ID } from "../src/lib/entitlements.ts";
import { signInAs } from "./apple-sign-in.ts";

export const BASE = "https://api.seasign.app";
export const BUNDLE_ID = "technology.artisan.seasign";
export const MINUTE = 60_000;
export const HOUR = 3_600_000;
export const DAY = 86_400_000;

export const db = () => drizzle(env.DB);

let pem = "";
const bytesToBase64 = (bytes: ArrayBuffer | Uint8Array) => btoa(String.fromCharCode(...new Uint8Array(bytes)));
const toBase64url = (text: string) => bytesToBase64(new TextEncoder().encode(text)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");

/** Call at the top of a test file: applies the migrations and makes the test-only In-App Purchase key. */
export function setUpWorld(): void {
  beforeAll(async () => {
    await applyD1Migrations(env.DB, env.TEST_MIGRATIONS);
    const pair = (await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"])) as CryptoKeyPair;
    const pkcs8 = (await crypto.subtle.exportKey("pkcs8", pair.privateKey)) as ArrayBuffer;
    pem = `-----BEGIN PRIVATE KEY-----\n${bytesToBase64(pkcs8).replace(/(.{64})/g, "$1\n")}\n-----END PRIVATE KEY-----\n`;
  });
}

/** A stand-in for a Rate Limiting binding: records keys, and allows or refuses as told. */
export class FakeLimiter {
  keys: string[] = [];
  mode: "allow" | "refuse" = "allow";
  async limit({ key }: { key: string }): Promise<{ success: boolean }> {
    this.keys.push(key);
    return { success: this.mode === "allow" };
  }
}

export let perUser = new FakeLimiter();
export function resetLimiter(): void {
  perUser = new FakeLimiter();
}

/** The Worker's environment for a test: App Store secrets and the fake per-account limiter, plus `extra`. */
export function bindings(extra: Record<string, unknown> = {}): CloudflareBindings {
  return {
    ...env,
    APPSTORE_KEY: pem,
    APPSTORE_KEY_ID: "TESTKEY222",
    APPSTORE_ISSUER_ID: "57246542-96fe-1a63-e053-0824d0110222",
    [APPLE_CHECK_LIMITS.perUser.binding]: perUser,
    ...extra,
  } as unknown as CloudflareBindings;
}

const jws = (payload: Record<string, unknown>) => `${toBase64url(JSON.stringify({ alg: "ES256", x5c: ["MIIB"] }))}.${toBase64url(JSON.stringify(payload))}.c2lnbmF0dXJl`;

/** Apple's StatusResponse for one subscription. Defaults: active base subscription, a month left, signed now (`signedAt` for another signing time). */
export function appleAnswer(spec: { originalTransactionId: string; status?: number; productId?: string; expiresAt?: number; signedAt?: number }): Response {
  const now = Date.now();
  const signedAt = spec.signedAt ?? now;
  const productId = spec.productId ?? SUBSCRIPTION_PRODUCT_ID;
  const transaction = {
    transactionId: `${spec.originalTransactionId.slice(0, -2)}99`,
    originalTransactionId: spec.originalTransactionId,
    bundleId: BUNDLE_ID,
    productId,
    expiresDate: spec.expiresAt ?? now + 30 * DAY,
    signedDate: signedAt,
    environment: "Production",
    appAccountToken: "7d3c1f0a-2b4e-4c6d-8e9f-0a1b2c3d4e5f",
    type: "Auto-Renewable Subscription",
  };
  const renewal = { originalTransactionId: spec.originalTransactionId, autoRenewProductId: productId, signedDate: signedAt, environment: "Production" };
  const body = {
    environment: "Production",
    bundleId: BUNDLE_ID,
    appAppleId: 6700000000,
    data: [
      {
        subscriptionGroupIdentifier: "21000001",
        lastTransactions: [{ originalTransactionId: spec.originalTransactionId, status: spec.status ?? 1, signedTransactionInfo: jws(transaction), signedRenewalInfo: jws(renewal) }],
      },
    ],
  };
  return new Response(JSON.stringify(body), { status: 200, headers: { "content-type": "application/json" } });
}

/** Replaces fetch: Apple's hosts answer with `apple(id)`; anything else is recorded as a problem. Install AFTER signing in. */
export function stubApple(apple?: (transactionId: string) => Response | Promise<Response>) {
  const appleCalls: string[] = [];
  const problems: string[] = [];
  const spy = vi.spyOn(globalThis, "fetch").mockImplementation(async (input, init) => {
    const request = new Request(input as RequestInfo, init);
    const url = new URL(request.url);
    if (url.origin === APPSTORE_HOSTS.Production || url.origin === APPSTORE_HOSTS.Sandbox) {
      appleCalls.push(/^\/inApps\/v1\/subscriptions\/([^/]+)$/.exec(url.pathname)?.[1] ?? "");
      if (!apple) {
        problems.push("Apple was asked");
        return new Response("unexpected", { status: 500 });
      }
      return apple(appleCalls.at(-1)!);
    }
    problems.push(`unexpected request to ${url.origin}`);
    throw new Error("Unexpected outbound request");
  });
  return { appleCalls, problems, spy };
}

let serial = 0;
export const nextTransactionId = () => `20000002220${String(++serial).padStart(5, "0")}`;

/** Writes an entitlement row. Defaults: active base subscription, days left, confirmed a minute ago. */
export async function insertRow(userId: string, extra: Partial<Entitlement> = {}): Promise<Entitlement> {
  const now = Date.now();
  const values: Entitlement = {
    originalTransactionId: nextTransactionId(),
    userId,
    productId: SUBSCRIPTION_PRODUCT_ID,
    environment: "Production",
    state: "active",
    expiresAt: now + 3 * DAY,
    revokedAt: null,
    signedAt: now - 2 * DAY,
    updatedAt: now - 2 * DAY,
    confirmedAt: now - MINUTE,
    ...extra,
  };
  await db().insert(entitlements).values(values);
  return values;
}

/** Signs in as a new Apple account; with `row` (default: an active base row), writes that entitlement too. */
export async function account(row: Partial<Entitlement> | null = {}): Promise<{ bearer: string; userId: string; row: Entitlement | null }> {
  const { bearer, userId } = await signInAs(`apple-sub-222-${++serial}`);
  const written = row ? await insertRow(userId, row) : null;
  return { bearer, userId, row: written };
}

/** A request to the Worker as `bearer` (null: no Authorization header). */
export function call(method: "GET" | "POST", path: string, bearer: string | null, body?: unknown, envBindings: CloudflareBindings = bindings(), headers: Record<string, string> = {}) {
  return app.request(
    `${BASE}${path}`,
    {
      method,
      headers: { ...(body !== undefined ? { "content-type": "application/json" } : {}), ...(bearer ? { authorization: `Bearer ${bearer}` } : {}), ...headers },
      ...(body !== undefined ? { body: typeof body === "string" ? body : JSON.stringify(body) } : {}),
    },
    envBindings,
  );
}
