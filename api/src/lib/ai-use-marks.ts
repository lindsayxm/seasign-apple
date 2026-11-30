// The day's AI search kept across account deletion (task 223; decision 4 of
// the lead's note of 2026-11-27). Table `ai_search_marks` (src/db/schema.ts,
// migration 0008).
//
// Deleting an account deletes its `ai_searches` rows, and one Apple
// subscription can then be linked to a new account (the entitlement row went
// with the old one). Without a mark, delete-and-relink would give the same
// subscription a second AI search the same UTC day. So the deletion's batch
// writes one mark per subscription of the account and per day on which the
// account has an `ai_searches` row (today and yesterday only; see below), and
// POST /v1/discover refuses the day when the session's account holds a
// subscription marked for today.
//
// A mark names no person: its ID is an HMAC-SHA-256 of
// `<original transaction ID>:<UTC day>`, keyed from the server's auth secret
// (BETTER_AUTH_SECRET, which both routes need anyway: requireSession refuses
// without it). A plain SHA-256 would do for matching, but transaction IDs are
// short runs of digits, so anyone holding the table could test candidate IDs
// against it; with the key they cannot. If the secret changes, marks stop
// matching: at most two days of carried use are lost (fails open, by design
// of the short life).
//
// Any row of the day counts as use: since task 243 every reservation uses the
// day whatever the call did (nothing gives a day back), and a leftover
// "released" row from before task 243 counts too. So a person who deletes and
// relinks after a failed search waits until the next UTC day, as they would
// without deleting. Failing closed here is the cheap side.
import { utcDay } from "./ai-searches.ts";

const DAY_MS = 86_400_000;
const MAX_IDS_PER_QUERY = 90;

/** A mark lives until the start of the second UTC day after its day. */
export function markExpiry(day: string): number {
  return Date.parse(`${day}T00:00:00Z`) + 2 * DAY_MS;
}

const keys = new Map<string, Promise<CryptoKey>>();

function hmacKey(secret: string): Promise<CryptoKey> {
  let key = keys.get(secret);
  if (!key) {
    key = crypto.subtle.importKey("raw", new TextEncoder().encode(`seasign-ai-use-mark:v1:${secret}`), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
    keys.clear();
    keys.set(secret, key);
  }
  return key;
}

/** The mark's ID for one subscription and one UTC day (YYYY-MM-DD). */
export async function markId(secret: string, originalTransactionId: string, day: string): Promise<string> {
  const mac = await crypto.subtle.sign("HMAC", await hmacKey(secret), new TextEncoder().encode(`${originalTransactionId}:${day}`));
  return [...new Uint8Array(mac)].map((byte) => byte.toString(16).padStart(2, "0")).join("");
}

/**
 * The days a deletion at `now` marks, when the account has a row for them:
 * today, and yesterday too, because /v1/discover reads its clock before the
 * gate, so a request that read 23:59:59 can still reserve yesterday's day
 * just after midnight (the same reason ai-searches.ts keeps yesterday's row).
 */
export function markedDays(now: number): string[] {
  return [utcDay(now), utcDay(now - DAY_MS)];
}

/**
 * The statements the deletion's batch runs first (before the user row and
 * its `ai_searches` rows are deleted): clear expired marks, then, for each of
 * the account's subscriptions and each marked day, insert the mark only if
 * the account has an `ai_searches` row for that day. The test of that row is
 * inside the insert, in the same transaction as the delete that follows.
 */
export async function markStatements(db: D1Database, secret: string, userId: string, originalTransactionIds: string[], now: number): Promise<D1PreparedStatement[]> {
  const statements = [db.prepare("DELETE FROM ai_search_marks WHERE expires_at <= ?1").bind(now)];
  for (const day of markedDays(now)) {
    for (const id of originalTransactionIds) {
      statements.push(
        db
          .prepare(
            "INSERT INTO ai_search_marks (id, expires_at) SELECT ?1, ?2 WHERE EXISTS (SELECT 1 FROM ai_searches WHERE user_id = ?3 AND day = ?4) ON CONFLICT (id) DO NOTHING",
          )
          .bind(await markId(secret, id, day), markExpiry(day), userId, day),
      );
    }
  }
  return statements;
}

/**
 * Whether any subscription of `userId` carries today's AI search over from a
 * deleted account. "unavailable" on a D1 error: the caller refuses (503), it
 * never lets the search through. Scoped by the session's user ID.
 */
export async function carriedUseToday(db: D1Database, secret: string, userId: string, now: number): Promise<"carried" | "clear" | "unavailable"> {
  try {
    const { results } = await db.prepare("SELECT original_transaction_id AS id FROM entitlements WHERE user_id = ?1").bind(userId).all<{ id: string }>();
    if (results.length === 0) return "clear";
    const day = utcDay(now);
    const ids = await Promise.all(results.map((row) => markId(secret, row.id, day)));
    // D1 binds at most 100 parameters per statement; an account has a few rows.
    for (let start = 0; start < ids.length; start += MAX_IDS_PER_QUERY) {
      const slice = ids.slice(start, start + MAX_IDS_PER_QUERY);
      const found = await db
        .prepare(`SELECT 1 FROM ai_search_marks WHERE expires_at > ?1 AND id IN (${slice.map((_, index) => `?${index + 2}`).join(", ")}) LIMIT 1`)
        .bind(now, ...slice)
        .first();
      if (found) return "carried";
    }
    return "clear";
  } catch {
    console.error("ai-use-marks: could not check for a carried search");
    return "unavailable";
  }
}
