// The world the /v1/discover tests run in (task 224): a real bearer session
// (test/apple-sign-in.ts), entitlement rows written straight into D1, Apple's
// App Store Server API and Anthropic both answered by one stubbed fetch that
// records every call, and the Worker's bindings with a test-only In-App
// Purchase key, a fake per-account limiter and a fake ANTHROPIC_API_KEY.
// Nothing here is a real key and nothing leaves the test.
import { applyD1Migrations } from "cloudflare:test";
import { env } from "cloudflare:workers";
import { drizzle } from "drizzle-orm/d1";
import { beforeAll, vi } from "vitest";
import { app } from "../src/app.ts";
import { aiSearches, entitlements, type Entitlement } from "../src/db/schema.ts";
import { APPLE_CHECK_LIMITS } from "../src/lib/apple-recheck.ts";
import { APPSTORE_HOSTS, TRANSACTION_ID_NOT_FOUND } from "../src/lib/appstore.ts";
import { AI_SUBSCRIPTION_PRODUCT_ID } from "../src/lib/entitlements.ts";
import { signInAs } from "./apple-sign-in.ts";
import { ANTHROPIC_URL, FAKE_KEY } from "./discover-fixtures.ts";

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

/** The Worker's environment for a test: App Store secrets, the fake per-account limiter, and the fake Anthropic key. */
export function bindings(extra: Record<string, unknown> = {}): CloudflareBindings {
  return {
    ...env,
    APPSTORE_KEY: pem,
    APPSTORE_KEY_ID: KEY_ID,
    APPSTORE_ISSUER_ID: ISSUER_ID,
    ANTHROPIC_API_KEY: FAKE_KEY,
    [APPLE_CHECK_LIMITS.perUser.binding]: perUser,
    ...extra,
  } as unknown as CloudflareBindings;
}

// ───────────────────────── Apple's answers ─────────────────────────

const jws = (payload: Record<string, unknown>) => `${toBase64url(JSON.stringify({ alg: "ES256", x5c: ["MIIB"] }))}.${toBase64url(JSON.stringify(payload))}.c2lnbmF0dXJl`;

export type AppleItem = {
  originalTransactionId: string;
  status?: number;
  productId?: string;
  expiresAt?: number;
  revokedAt?: number;
  signedAt?: number;
};

/** Apple's StatusResponse for one subscription. Defaults: active AI subscription, a month left, signed now. */
export function appleAnswer(spec: AppleItem): Response {
  const now = Date.now();
  const transaction: Record<string, unknown> = {
    transactionId: `${spec.originalTransactionId.slice(0, -2)}99`,
    originalTransactionId: spec.originalTransactionId,
    bundleId: BUNDLE_ID,
    productId: spec.productId ?? AI_SUBSCRIPTION_PRODUCT_ID,
    expiresDate: spec.expiresAt ?? now + 30 * DAY,
    signedDate: spec.signedAt ?? now,
    environment: "Production",
    appAccountToken: "7d3c1f0a-2b4e-4c6d-8e9f-0a1b2c3d4e5f",
    type: "Auto-Renewable Subscription",
  };
  if (spec.revokedAt !== undefined) transaction.revocationDate = spec.revokedAt;
  const renewal = { originalTransactionId: spec.originalTransactionId, autoRenewProductId: spec.productId ?? AI_SUBSCRIPTION_PRODUCT_ID, signedDate: spec.signedAt ?? now, environment: "Production" };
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

export const appleNotFound = () => new Response(JSON.stringify({ errorCode: TRANSACTION_ID_NOT_FOUND, errorMessage: "Transaction id not found." }), { status: 404 });

// ───────────────────────── the stubbed outside world ─────────────────────────

export type AnthropicCall = { headers: [string, string][]; body: string };
export type AnthropicReply = (call: AnthropicCall, signal: AbortSignal | undefined, index: number) => Response | Promise<Response>;

/**
 * Replaces fetch. Apple's two hosts answer with `apple(transactionId)`;
 * Anthropic's endpoint with `anthropic(...)`. Each call is recorded. Any
 * other request is recorded as a problem and refused. Install it AFTER
 * signing in (signInAs restores fetch when it finishes).
 */
export function stubOutbound(options: { apple?: (transactionId: string) => Response | Promise<Response>; anthropic?: AnthropicReply } = {}) {
  const appleCalls: string[] = [];
  const anthropicCalls: AnthropicCall[] = [];
  const problems: string[] = [];
  const spy = vi.spyOn(globalThis, "fetch").mockImplementation(async (input, init) => {
    const request = new Request(input as RequestInfo, init);
    const url = new URL(request.url);
    if (url.origin === APPSTORE_HOSTS.Production || url.origin === APPSTORE_HOSTS.Sandbox) {
      const id = /^\/inApps\/v1\/subscriptions\/([^/]+)$/.exec(url.pathname)?.[1] ?? "";
      appleCalls.push(id);
      if (!request.headers.get("authorization")?.startsWith("Bearer ")) problems.push("Apple request without a token");
      if (!options.apple) {
        problems.push("Apple was asked");
        return new Response("unexpected", { status: 500 });
      }
      return options.apple(id);
    }
    if (request.url === ANTHROPIC_URL) {
      const call = { headers: [...request.headers], body: await request.text() };
      anthropicCalls.push(call);
      if (!options.anthropic) {
        problems.push("Anthropic was called");
        return new Response("unexpected", { status: 500 });
      }
      return options.anthropic(call, init?.signal ?? undefined, anthropicCalls.length - 1);
    }
    problems.push(`unexpected request to ${url.origin}`);
    throw new Error("Unexpected outbound request");
  });
  return { appleCalls, anthropicCalls, problems, spy };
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

/** Signs in as a new Apple account; with `row` (default: a fresh active AI row), writes that entitlement too. */
export async function account(row: Partial<Entitlement> | null = {}): Promise<{ bearer: string; userId: string; row: Entitlement | null }> {
  const { bearer, userId } = await signInAs(`apple-sub-224-${++serial}`);
  const written = row ? await insertRow(userId, row) : null;
  return { bearer, userId, row: written };
}

export const INTERESTS = ["tide pools", "new telescopes"];

/** POST /v1/discover as `bearer` (none: no Authorization header), optionally with an execution context. */
export function discover(
  bearer: string | null,
  body: unknown = { interests: INTERESTS },
  envBindings: CloudflareBindings = bindings(),
  headers: Record<string, string> = {},
  executionCtx?: ExecutionContext,
) {
  return app.request(
    `${BASE}/v1/discover`,
    {
      method: "POST",
      headers: { "content-type": "application/json", ...(bearer ? { authorization: `Bearer ${bearer}` } : {}), ...headers },
      body: typeof body === "string" ? body : JSON.stringify(body),
    },
    envBindings,
    executionCtx,
  );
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

/**
 * A D1 binding whose statements matching `pattern` wait for `release()`
 * before they run; `reached` resolves when the first one is waiting.
 */
export function heldDb(pattern: RegExp) {
  const real = env.DB;
  let release!: () => void;
  const gate = new Promise<void>((resolve) => (release = resolve));
  let reach!: () => void;
  const reached = new Promise<void>((resolve) => (reach = resolve));
  const hold = (statement: D1PreparedStatement): D1PreparedStatement =>
    new Proxy(statement, {
      get(target, property) {
        if (property === "bind") return (...values: unknown[]) => hold(target.bind(...values));
        if (property === "all" || property === "raw" || property === "first" || property === "run") {
          return async (...args: unknown[]) => {
            reach();
            await gate;
            return (Reflect.get(target, property, target) as (...a: unknown[]) => unknown).apply(target, args);
          };
        }
        const value = Reflect.get(target, property, target);
        return typeof value === "function" ? value.bind(target) : value;
      },
    });
  const db = new Proxy(real, {
    get(target, property) {
      if (property === "prepare") return (query: string) => (pattern.test(query) ? hold(target.prepare(query)) : target.prepare(query));
      const value = Reflect.get(target, property, target);
      return typeof value === "function" ? value.bind(target) : value;
    },
  });
  return { db, release, reached };
}

/** The ai_searches rows, all accounts. */
export const searchRows = () => db().select().from(aiSearches);

/** Deletes every row the discover tests write between tests. */
export async function clearRows(): Promise<void> {
  await db().delete(aiSearches);
  await db().delete(entitlements);
}

/** A D1 binding whose statements matching `pattern` fail. */
export function brokenDb(pattern: RegExp) {
  const real = env.DB;
  return new Proxy(real, {
    get(target, property) {
      if (property === "prepare") {
        return (query: string) => {
          if (pattern.test(query)) throw new Error("D1_ERROR: simulated failure tide pools");
          return target.prepare(query);
        };
      }
      const value = Reflect.get(target, property, target);
      return typeof value === "function" ? value.bind(target) : value;
    },
  });
}

/** Records every console line, so a test can check that nothing secret was logged. */
export function recordConsole(): string[] {
  const logged: string[] = [];
  for (const method of ["log", "info", "warn", "error", "debug", "trace"] as const) {
    vi.spyOn(console, method).mockImplementation((...args: unknown[]) => {
      logged.push(args.map((arg) => (arg instanceof Error ? `${arg.message} ${arg.stack}` : typeof arg === "string" ? arg : JSON.stringify(arg))).join(" "));
    });
  }
  return logged;
}
