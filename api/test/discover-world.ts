// A world of accounts with subscriptions (task 224; used since by the account
// deletion and Sign in with Apple notification tests): a real bearer session
// (test/apple-sign-in.ts), entitlement rows written straight into D1, and the
// Worker's bindings with a test-only In-App Purchase key and a fake
// per-account limiter. Since task 255 it has nothing of AI search (which needs
// no account; test/discover.test.ts) and sets no AI key: the server holds none.
// Nothing here is a real key and nothing leaves the test.
import { applyD1Migrations } from "cloudflare:test";
import { env } from "cloudflare:workers";
import { drizzle } from "drizzle-orm/d1";
import { beforeAll } from "vitest";
import { entitlements, type Entitlement } from "../src/db/schema.ts";
import { APPLE_CHECK_LIMITS } from "../src/lib/apple-recheck.ts";
import { AI_SUBSCRIPTION_PRODUCT_ID } from "../src/lib/entitlements.ts";

export const BASE = "https://api.seasign.app";
export const BUNDLE_ID = "technology.artisan.seasign";
export const KEY_ID = "TESTKEY224";
export const ISSUER_ID = "57246542-96fe-1a63-e053-0824d0110224";
export const MINUTE = 60_000;
export const HOUR = 3_600_000;
export const DAY = 86_400_000;

export const db = () => drizzle(env.DB);

let pem = "";
const bytesToBase64 = (bytes: ArrayBuffer | Uint8Array) => btoa(String.fromCharCode(...new Uint8Array(bytes)));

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

/** The Worker's environment for a test: App Store secrets and the fake per-account limiter. */
export function bindings(extra: Record<string, unknown> = {}): CloudflareBindings {
  return {
    ...env,
    APPSTORE_KEY: pem,
    APPSTORE_KEY_ID: KEY_ID,
    APPSTORE_ISSUER_ID: ISSUER_ID,
    [APPLE_CHECK_LIMITS.perUser.binding]: perUser,
    ...extra,
  } as unknown as CloudflareBindings;
}

// ───────────────────────── accounts and rows ─────────────────────────

let serial = 0;
/** A new original transaction ID, unique in the file. */
export const nextTransactionId = () => `20000002240${String(++serial).padStart(5, "0")}`;

/** Writes an entitlement row. Defaults: active AI subscription, days left, confirmed with Apple a minute ago. */
export async function insertRow(userId: string, extra: Partial<Entitlement> = {}): Promise<Entitlement> {
  const now = Date.now();
  const values: Entitlement = {
    originalTransactionId: nextTransactionId(),
    userId,
    productId: AI_SUBSCRIPTION_PRODUCT_ID,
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

/** A stand-in execution context that records what is handed to waitUntil. */
export function fakeExecutionContext() {
  const waited: Promise<unknown>[] = [];
  const ctx = {
    waitUntil(promise: Promise<unknown>) {
      waited.push(promise);
    },
    passThroughOnException() {},
    props: {},
  } as unknown as ExecutionContext;
  return { ctx, waited };
}
