// One AI search per account per UTC day, and the day's kept result (task 224;
// plan plans/2026-11-27-two-tiers-and-own-ai-key.md, "The daily limit"). The
// table is `ai_searches` (src/db/schema.ts, migration 0005).
//
// Why D1 and not KV: the reservation must be atomic (two requests at once may
// not both pass), which KV cannot do; the kept result must be readable right
// after it is written, which KV does not promise across locations; and the
// row holds a person's interests, so it goes with the account when the
// account is deleted (foreign key, cascade). One row does both jobs.
//
// Every query is scoped by the session's user ID, never by client input. A D1
// error is never logged with its text (Drizzle's message carries the bound
// values: the user ID and the result, which names the interests): each
// function catches it and reports a fixed outcome.
import { and, eq, lt, sql } from "drizzle-orm";
import type { DrizzleD1Database } from "drizzle-orm/d1";
import { aiSearches } from "../db/schema.ts";
import type { DiscoverItem } from "../llm/results.ts";

/** The day's kept answer, as stored. */
export type KeptSearch = { items: DiscoverItem[]; searchedAt: string };

const DAY_MS = 86_400_000;

/**
 * Give-backs allowed per account per UTC day (task 224's review). After the
 * second, a failed call keeps the day used, so one account causes at most
 * three calls to Anthropic a day, whatever Anthropic or the network does.
 */
export const MAX_GIVE_BACKS = 2;

/** The UTC day of `now` (Unix ms), YYYY-MM-DD: the day of the limit. The phone's time zone is not trusted for it. */
export const utcDay = (now: number) => new Date(now).toISOString().slice(0, 10);

/** Seconds from `now` to the next UTC midnight, at least 1: when the limit resets. */
export function secondsToNextUtcDay(now: number): number {
  const next = Date.UTC(new Date(now).getUTCFullYear(), new Date(now).getUTCMonth(), new Date(now).getUTCDate() + 1);
  return Math.max(1, Math.ceil((next - now) / 1000));
}

/**
 * reserved: this request holds the day's search and may call Anthropic.
 * kept: the day's search already ran; here is its result (no call).
 * used: the day's search is running now or ended without a kept result
 * (its outcome unknown); no call.
 * unavailable: D1 failed; no call.
 */
export type Reservation = { outcome: "reserved" } | { outcome: "kept"; kept: KeptSearch } | { outcome: "used" } | { outcome: "unavailable" };

/**
 * Takes the day's search for `userId`, in one statement, before Anthropic is
 * called: `INSERT ... ON CONFLICT (user_id, day) DO UPDATE SET state =
 * 'reserved' WHERE state = 'released' RETURNING`. A new day, or a day whose
 * reservation was given back, is taken; only the request whose statement
 * returns a row may call Anthropic. Otherwise the existing row is read: a
 * kept result is answered, anything else is "used".
 */
export async function reserveDailySearch(db: DrizzleD1Database, userId: string, now: number): Promise<Reservation> {
  const day = utcDay(now);
  try {
    const taken = await db
      .insert(aiSearches)
      .values({ userId, day, state: "reserved", result: null, createdAt: now, updatedAt: now, giveBacks: 0 })
      .onConflictDoUpdate({
        target: [aiSearches.userId, aiSearches.day],
        set: { state: "reserved", updatedAt: now },
        setWhere: eq(aiSearches.state, "released"),
      })
      .returning({ userId: aiSearches.userId });
    if (taken.length > 0) {
      await forgetOldDays(db, userId, now);
      return { outcome: "reserved" };
    }
    const [row] = await db
      .select({ userId: aiSearches.userId, state: aiSearches.state, result: aiSearches.result })
      .from(aiSearches)
      .where(and(eq(aiSearches.userId, userId), eq(aiSearches.day, day)));
    if (!row || row.userId !== userId || row.state !== "done" || typeof row.result !== "string") return { outcome: "used" };
    const kept = parseKept(row.result);
    return kept ? { outcome: "kept", kept } : { outcome: "used" };
  } catch {
    console.error("ai-searches: reserving failed");
    return { outcome: "unavailable" };
  }
}

/**
 * A user's rows from before yesterday hold old interests and are no longer
 * needed. Yesterday's row is kept on purpose (task 224's review): the route
 * reads its clock before the gate, so a request that read 23:59:59 can reach
 * its insert after another request reserved the next day; with yesterday's
 * row gone it would reserve that day a second time. Best effort: a failure
 * only leaves old rows.
 */
async function forgetOldDays(db: DrizzleD1Database, userId: string, now: number): Promise<void> {
  try {
    await db.delete(aiSearches).where(and(eq(aiSearches.userId, userId), lt(aiSearches.day, utcDay(now - DAY_MS))));
  } catch {
    console.error("ai-searches: clearing old days failed");
  }
}

function parseKept(text: string): KeptSearch | null {
  try {
    const value = JSON.parse(text) as unknown;
    if (typeof value !== "object" || value === null) return null;
    const { items, searchedAt } = value as { items?: unknown; searchedAt?: unknown };
    if (!Array.isArray(items) || typeof searchedAt !== "string") return null;
    return { items: items as DiscoverItem[], searchedAt };
  } catch {
    return null;
  }
}

/**
 * Keeps the day's result on the reservation `userId` holds. False when it
 * could not be written; the reservation then stays and the day stays used
 * (the search was billed).
 */
export async function keepDailySearch(db: DrizzleD1Database, userId: string, now: number, kept: KeptSearch): Promise<boolean> {
  try {
    const written = await db
      .update(aiSearches)
      .set({ state: "done", result: JSON.stringify(kept), updatedAt: now })
      .where(and(eq(aiSearches.userId, userId), eq(aiSearches.day, utcDay(now)), eq(aiSearches.state, "reserved")))
      .returning({ userId: aiSearches.userId });
    return written.length > 0;
  } catch {
    console.error("ai-searches: keeping the result failed");
    return false;
  }
}

/**
 * Gives the day's reservation back, at most MAX_GIVE_BACKS times a day,
 * counted in the same statement: `UPDATE ... SET state = 'released',
 * give_backs = give_backs + 1 WHERE ... state = 'reserved' AND give_backs <
 * 2 RETURNING`. Only for a call Anthropic did not bill
 * (DiscoverFailure.billable false). True when it was given back; past the
 * cap, or on a D1 error, the day stays used.
 */
export async function releaseDailySearch(db: DrizzleD1Database, userId: string, now: number): Promise<boolean> {
  try {
    const released = await db
      .update(aiSearches)
      .set({ state: "released", giveBacks: sql`${aiSearches.giveBacks} + 1`, updatedAt: Date.now() })
      .where(and(eq(aiSearches.userId, userId), eq(aiSearches.day, utcDay(now)), eq(aiSearches.state, "reserved"), lt(aiSearches.giveBacks, MAX_GIVE_BACKS)))
      .returning({ userId: aiSearches.userId });
    return released.length > 0;
  } catch {
    console.error("ai-searches: giving the reservation back failed");
    return false;
  }
}
