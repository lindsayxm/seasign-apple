// Asking Apple again about subscriptions that are already linked (task 228;
// plan plans/2026-11-27-two-tiers-and-own-ai-key.md, "How the server checks a
// subscription", item 7 and the hourly re-check before AI search).
//
// `refreshFromApple` re-asks the App Store Server API (src/lib/appstore.ts)
// for an account's rows and records Apple's answer for each row it names. It
// is used by the notifications route (src/routes/apple-notifications.ts) for
// the one row a notification names, and is there for the discover gate (when
// a record was last confirmed more than an hour ago) and for an expired row
// before a paid route refuses: a lost renewal notification must not lock out
// a payer, and a lost refund must not extend access.
//
// THE HARD RULE (memory/decisions/2026-11-24-subscription-gate-and-ai-lapse-
// rule.md): a re-check never makes anyone active beyond what Apple answers,
// and a failure to reach Apple changes nothing, so the stored row still says
// only what Apple last said. The outcome is "refreshed" only when Apple
// answered about every row asked; anything else is "unavailable", and the
// caller that needs a fresh answer (discover) refuses.
//
// - Update only: rows are never inserted here. Apple's answer lists every
//   subscription of the customer's Apple ID; one that is not linked has not
//   passed the link route's purchase-token check and is left alone.
// - A subscription Apple marks `isUpgraded` is recorded as "upgraded" (never
//   active) whatever its status, so an old base row does not stay active
//   beside the AI subscription that replaced it.
// - Apple answering that it does not know a stored row's transaction ID, or
//   leaving the row out of its answer, or an answer for another bundle ID,
//   writes nothing for that row's facts: the row stays as Apple last
//   described it and the outcome is "unavailable". Only on Apple's explicit
//   not-found answer (TransactionIdNotFoundError 4040010 from the host or
//   hosts asked, or InvalidTransactionIdError 4000006), and only when the row
//   already grants nothing at that moment (not active, revoked, or past its
//   expiry), does its confirmation time move to now (task 233,
//   markNotKnownToApple): a "stamp", so a lapsed-looking row Apple does not
//   know is not asked about on every request. A stamp lapses after
//   STAMP_MAX_AGE_MS (24 hours), when the row is asked about again
//   (renewal-recheck.ts). An unexpired active row is never stamped, and
//   nothing else (a row left out, an empty answer, an answer the record
//   refuses, an unknown product, a clock difference) stamps anything.
// - Each row is asked of the environment Apple named for it earlier
//   (production or sandbox), so a sandbox row costs no production request.
//   One answer covers every row of the account that it lists, so an account
//   with a base and an AI row from one Apple ID costs one request.
import { and, eq, isNotNull, isNull, lte, ne, or } from "drizzle-orm";
import type { DrizzleD1Database } from "drizzle-orm/d1";
import { entitlements } from "../db/schema.ts";
import { TRANSACTION_ID_PATTERN, getAllSubscriptionStatuses, type AppStoreConfig, type StatusLookup } from "./appstore.ts";
import { APPLE_ENVIRONMENTS, UPGRADED_STATE, recordRecheckedSubscription, type AppleEnvironment } from "./entitlements.ts";

/**
 * The limits on App Store Server API requests, besides each route's
 * per-address limit (RATE_LIMITS in src/lib/rate-limit.ts). Each must equal
 * its binding's `simple` block under "ratelimits" in wrangler.jsonc
 * (test/rate-limit.test.ts checks). The Workers Rate Limiting binding counts
 * per Cloudflare location and is eventually consistent: a brake, not an
 * exact quota. Apple's own limit for Get All Subscription Statuses is 50
 * requests a second per app in production and 5 in the sandbox, enforced
 * hourly ("Identifying rate limits").
 */
export const APPLE_CHECK_LIMITS = {
  /** Notifications: per original transaction ID, counted for every readable ID. Apple sends one notification per event per subscription and retries hours apart. */
  perSubscription: { binding: "RATE_LIMIT_APPLE_SUBSCRIPTION", namespaceId: "19011", limit: 5, period: 60 },
  /** Notifications: every App Store Server API request they cause, one shared key. */
  all: { binding: "RATE_LIMIT_APPLE_CHECKS", namespaceId: "19012", limit: 300, period: 60 },
  /**
   * Per account (task 227's review): the link route and the session-driven
   * re-checks (`refreshFromApple` with `limiter`), so many addresses under
   * free accounts cannot spend the In-App Purchase key's quota. A phone
   * links once after sign-in or a purchase and re-checks at most hourly.
   */
  perUser: { binding: "RATE_LIMIT_APPLE_USER", namespaceId: "19013", limit: 5, period: 60 },
} as const satisfies Record<string, { binding: keyof CloudflareBindings; namespaceId: string; limit: number; period: 10 | 60 }>;

export type AppleCheckLimit = (typeof APPLE_CHECK_LIMITS)[keyof typeof APPLE_CHECK_LIMITS];

/** The part of a Rate Limiting binding used here. */
export type Limiter = { limit(options: { key: string }): Promise<{ success: boolean }> };

/**
 * True when `key` is within its limit. A missing binding or a limiter that
 * throws lets the request through, logged as a fixed line, like the
 * per-address limits: these protect Apple's quota, not anyone's access.
 */
export async function withinAppleLimit(env: Partial<CloudflareBindings> | undefined, limit: AppleCheckLimit, key: string): Promise<boolean> {
  return withinLimiter(env?.[limit.binding], limit.binding, key);
}

async function withinLimiter(limiter: Limiter | undefined, name: string, key: string): Promise<boolean> {
  if (!limiter || typeof limiter.limit !== "function") {
    console.error(`apple-recheck: limiter ${name} is missing; not limited`);
    return true;
  }
  try {
    const outcome = await limiter.limit({ key });
    return outcome?.success !== false;
  } catch {
    console.error(`apple-recheck: limiter ${name} failed; request served`);
    return true;
  }
}

/** The per-account limiter's key. The user ID goes to the binding only, never to a log line. */
export const userLimitKey = (userId: string) => `user:${userId}`;

/** The most App Store Server API requests one refresh makes. An account has one or two rows; more Apple IDs than this is not a real account. */
export const MAX_LOOKUPS_PER_REFRESH = 5;

export type RefreshOutcome =
  /** Apple answered about every row asked, and each answer was recorded (or the row was gone). */
  | { outcome: "refreshed" }
  /** At least one row could not be confirmed: Apple unreachable or failing, an answer that does not name the row or is not ours, missing secrets, or a storage error. Rows Apple did answer about are recorded. */
  | { outcome: "unavailable" };

export type RefreshOptions = {
  /** Only rows last confirmed before this time (Unix ms), or never, are asked about: `now - 1 hour` for the discover gate. */
  confirmedBefore?: number;
  /** Only this row (a notification's original transaction ID). It must be one of the user's rows; otherwise nothing is asked. */
  originalTransactionId?: string;
  /**
   * The per-account limiter (`env.RATE_LIMIT_APPLE_USER`), asked before each
   * request to Apple with the user's key; over the limit the refresh stops
   * as "unavailable". Every caller driven by a session (discover, a paid
   * route) must pass it; the notifications route does not (see there).
   */
  limiter?: Limiter;
};

const isEnvironment = (value: unknown): value is AppleEnvironment => (APPLE_ENVIRONMENTS as readonly unknown[]).includes(value);

/**
 * Records Apple's answer for each of `userId`'s rows (`own`) that it lists.
 * Returns the IDs confirmed. Throws only the fixed storage error.
 */
async function applyAnswer(
  db: DrizzleD1Database,
  userId: string,
  config: AppStoreConfig,
  lookup: Extract<StatusLookup, { outcome: "found" }>,
  own: ReadonlySet<string>,
  now: number,
): Promise<Set<string>> {
  const confirmed = new Set<string>();
  // An ID that any record in this answer did not confirm stays unconfirmed,
  // whatever else the answer says about it (task 228's review; appstore.ts
  // already refuses an answer listing one ID twice).
  const refused = new Set<string>();
  if (lookup.bundleId !== config.bundleId) return confirmed;
  for (const subscription of lookup.subscriptions) {
    if (!own.has(subscription.originalTransactionId) || subscription.bundleId !== config.bundleId) continue;
    const recorded = await recordRecheckedSubscription(
      db,
      userId,
      {
        originalTransactionId: subscription.originalTransactionId,
        productId: subscription.productId,
        environment: subscription.environment,
        state: subscription.isUpgraded ? UPGRADED_STATE : subscription.state,
        expiresAt: subscription.expiresAt,
        revokedAt: subscription.revokedAt,
        signedAt: subscription.signedAt,
        transactionSignedAt: subscription.transactionSignedAt,
      },
      now,
    );
    // "invalid" (an unknown product, a time out of range, a signedDate far
    // ahead of this clock) and "unconfirmed" (an older answer more closed
    // than the active row) are not confirmations; "gone" needs none.
    if (!refused.has(subscription.originalTransactionId) && (recorded.outcome === "stored" || recorded.outcome === "stale" || recorded.outcome === "gone")) {
      confirmed.add(subscription.originalTransactionId);
    } else {
      refused.add(subscription.originalTransactionId);
      confirmed.delete(subscription.originalTransactionId);
    }
  }
  return confirmed;
}

/**
 * How long a stamp (markNotKnownToApple) holds: a stamped row is asked about
 * again once its stamp is older than this, so a payer stamped by mistake
 * recovers within a day without a notification or a link (task 233).
 */
export const STAMP_MAX_AGE_MS = 24 * 60 * 60 * 1000;

/**
 * After Apple has answered explicitly that it does not know a row's
 * transaction ID (task 233), moves the row's confirmation time to `now` so
 * the re-checks driven by a session stop asking about it on every request: a
 * row confirmed after its expiry no longer "looks lapsed" until the stamp is
 * STAMP_MAX_AGE_MS old (renewal-recheck.ts), and the AI gate's hourly
 * re-check waits an hour. Nothing else is written: state, expiry, revocation
 * and signedAt stay as Apple last described them (`factColumns` in
 * entitlements.ts stays their only writer), so a later link or answer from
 * Apple supersedes the row exactly as before and there is nothing to undo.
 *
 * THE HARD RULE: one UPDATE whose WHERE itself admits only a row that grants
 * nothing at `now` (not "active", revoked, or with no expiry or an expiry at
 * or before `now`), so it can never vouch for a row that could pass
 * `isActive`, now or later (its expiry is already past). Compare-and-set on
 * the signedAt and confirmedAt read before asking Apple: if anything wrote
 * the row since (a notification, a link, another re-check), nothing is
 * written. Scoped by the user ID and the original transaction ID. Throws only
 * the storage error the caller already turns into "unavailable".
 */
async function markNotKnownToApple(db: DrizzleD1Database, userId: string, row: { id: string; signedAt: number; confirmedAt: number | null }, now: number): Promise<void> {
  await db
    .update(entitlements)
    .set({ confirmedAt: now })
    .where(
      and(
        eq(entitlements.originalTransactionId, row.id),
        eq(entitlements.userId, userId),
        eq(entitlements.signedAt, row.signedAt),
        row.confirmedAt === null ? isNull(entitlements.confirmedAt) : eq(entitlements.confirmedAt, row.confirmedAt),
        or(ne(entitlements.state, "active"), isNotNull(entitlements.revokedAt), isNull(entitlements.expiresAt), lte(entitlements.expiresAt, now)),
      ),
    );
}

/**
 * Re-asks Apple about `userId`'s subscriptions and records the answers.
 * `userId` is the session's user ID, or for a notification the owner found by
 * the original transaction ID; never request input. `config` null (secrets
 * missing) is "unavailable". Never throws; log lines are fixed text.
 */
export async function refreshFromApple(
  db: DrizzleD1Database,
  config: AppStoreConfig | null,
  userId: string,
  now: number = Date.now(),
  options: RefreshOptions = {},
): Promise<RefreshOutcome> {
  if (!config) {
    console.error("apple-recheck: App Store Server API secrets are not set");
    return { outcome: "unavailable" };
  }
  try {
    const rows = await db
      .select({ id: entitlements.originalTransactionId, userId: entitlements.userId, environment: entitlements.environment, confirmedAt: entitlements.confirmedAt, signedAt: entitlements.signedAt })
      .from(entitlements)
      .where(eq(entitlements.userId, userId));
    const mine = rows.filter((row) => row.userId === userId);
    const own = new Set(mine.map((row) => row.id));
    const due = mine.filter(
      (row) =>
        (options.originalTransactionId === undefined || row.id === options.originalTransactionId) &&
        (options.confirmedBefore === undefined || row.confirmedAt === null || row.confirmedAt < options.confirmedBefore),
    );
    const pending = new Map(due.map((row) => [row.id, row]));
    let failed = false;
    let lookups = 0;
    while (pending.size > 0) {
      if (lookups >= MAX_LOOKUPS_PER_REFRESH) {
        console.error("apple-recheck: too many subscriptions on one account; the rest were not asked");
        failed = true;
        break;
      }
      const [id, row] = pending.entries().next().value!;
      pending.delete(id);
      lookups += 1;
      if (options.limiter && !(await withinLimiter(options.limiter, APPLE_CHECK_LIMITS.perUser.binding, userLimitKey(userId)))) {
        console.error("apple-recheck: the account's budget of calls to Apple is spent");
        return { outcome: "unavailable" };
      }
      const lookup = await getAllSubscriptionStatuses(config, id, Date.now(), isEnvironment(row.environment) ? row.environment : undefined);
      if (lookup.outcome === "unavailable") return { outcome: "unavailable" };
      if (lookup.outcome === "not_found") {
        console.error("apple-recheck: Apple does not know a linked subscription");
        // getAllSubscriptionStatuses also says not_found, without asking, for
        // an ID of the wrong shape; only an ID Apple was asked about is stamped.
        if (TRANSACTION_ID_PATTERN.test(id)) await markNotKnownToApple(db, userId, row, now);
        failed = true;
        continue;
      }
      const confirmed = await applyAnswer(db, userId, config, lookup, own, now);
      for (const other of confirmed) pending.delete(other);
      if (!confirmed.has(id)) {
        // Not a "does not know": nothing is stamped, and the caller answers 503.
        console.error("apple-recheck: Apple's answer did not confirm the subscription asked about");
        failed = true;
      }
    }
    return { outcome: failed ? "unavailable" : "refreshed" };
  } catch {
    console.error("apple-recheck: storage failed");
    return { outcome: "unavailable" };
  }
}
