// A world of accounts (task 224; used since by the account deletion and Sign
// in with Apple notification tests): a real bearer session
// (test/apple-sign-in.ts), old entitlement rows written straight into D1 (the
// table stays though nothing reads it since task 256, and deletion must still
// remove its rows), and the Worker's bindings. Since task 255 it has nothing
// of AI search (which needs no account; test/discover.test.ts) and sets no AI
// key: the server holds none. Since task 256 it sets no In-App Purchase key.
// Nothing here is a real key and nothing leaves the test.
import { applyD1Migrations } from "cloudflare:test";
import { env } from "cloudflare:workers";
import { drizzle } from "drizzle-orm/d1";
import { beforeAll } from "vitest";
import { entitlements, type Entitlement } from "../src/db/schema.ts";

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

// ───────────────────────── accounts and rows ─────────────────────────

let serial = 0;
/** A new original transaction ID, unique in the file. */
export const nextTransactionId = () => `20000002240${String(++serial).padStart(5, "0")}`;

/** Writes an entitlement row as the deleted subscription code once did. Defaults: an active AI subscription, days left, confirmed with Apple a minute ago. */
export async function insertRow(userId: string, extra: Partial<Entitlement> = {}): Promise<Entitlement> {
  const now = Date.now();
  const values: Entitlement = {
    originalTransactionId: nextTransactionId(),
    userId,
    productId: "technology.artisan.seasign.ai.monthly",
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
