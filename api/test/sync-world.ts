// The world the /v1/sync tests run in (task 222): real bearer sessions
// (test/apple-sign-in.ts) and a stubbed fetch that records any outbound
// request as a problem. Since task 256 sync needs a session and nothing else,
// so an account here has no entitlement row unless a test writes one with
// `insertRow` (to show such a row changes nothing). Nothing here is a real key
// and nothing leaves the test.
import { applyD1Migrations } from "cloudflare:test";
import { env } from "cloudflare:workers";
import { drizzle } from "drizzle-orm/d1";
import { beforeAll, vi } from "vitest";
import { app } from "../src/app.ts";
import { entitlements, type Entitlement } from "../src/db/schema.ts";
import { signInAs } from "./apple-sign-in.ts";

export const BASE = "https://api.seasign.app";
export const BUNDLE_ID = "technology.artisan.seasign";
export const MINUTE = 60_000;
export const HOUR = 3_600_000;
export const DAY = 86_400_000;

export const db = () => drizzle(env.DB);

/** Call at the top of a test file: applies the migrations. */
export function setUpWorld(): void {
  beforeAll(async () => {
    await applyD1Migrations(env.DB, env.TEST_MIGRATIONS);
  });
}

/** The Worker's environment for a test, plus `extra`. */
export function bindings(extra: Record<string, unknown> = {}): CloudflareBindings {
  return { ...env, ...extra } as unknown as CloudflareBindings;
}

/**
 * Replaces fetch: every outbound request is recorded in `problems` and fails
 * (sync makes none, to Apple or anyone). Install AFTER signing in: the
 * sign-in helper restores the real fetch.
 */
export function stubOutbound() {
  const problems: string[] = [];
  const spy = vi.spyOn(globalThis, "fetch").mockImplementation(async (input, init) => {
    const request = new Request(input as RequestInfo, init);
    problems.push(`unexpected request to ${new URL(request.url).origin}`);
    throw new Error("Unexpected outbound request");
  });
  return { problems, spy };
}

let serial = 0;
export const nextTransactionId = () => `20000002220${String(++serial).padStart(5, "0")}`;

/**
 * Writes an entitlement row as the deleted subscription code once did (the
 * table stays; nothing in the API reads it since task 256). Defaults: a row
 * that was active, with days left.
 */
export async function insertRow(userId: string, extra: Partial<Entitlement> = {}): Promise<Entitlement> {
  const now = Date.now();
  const values: Entitlement = {
    originalTransactionId: nextTransactionId(),
    userId,
    productId: "technology.artisan.seasign.monthly",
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

/** Signs in as a new Apple account. No entitlement row is written: none is needed. */
export async function account(): Promise<{ bearer: string; userId: string }> {
  const { bearer, userId } = await signInAs(`apple-sub-222-${++serial}`);
  return { bearer, userId };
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
