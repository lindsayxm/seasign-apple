// The entitlement record and the one check every paid route uses (task 221,
// plan plans/2026-11-24-account-and-subscription.md phase B2).
//
// THE PROJECT'S HARD RULE (memory/decisions/2026-11-24-subscription-gate-and-
// ai-lapse-rule.md): no AI feature and no request that costs money for a
// subscription that is not active, ever. A state that cannot be determined is
// not active. A failed renewal (Apple's billing grace period and billing
// retry) is not active: there is no grace period.
//
// So every path here fails closed. `isActive` says yes for exactly one shape
// of row; `activeEntitlement` never throws and turns a read error into
// "unreadable"; `requireEntitlement` lets a request through only on "active".
//
// Apple's data is verified by asking Apple (App Store Server API, Get All
// Subscription Statuses: src/lib/appstore.ts, task 227;
// memory/decisions/2026-11-27-user-decisions.md). The link route
// (src/routes/subscription.ts) calls `recordVerifiedSubscription` with the
// facts from Apple's answer, never with anything the phone sent.
//
// Two products in one subscription group (plans/2026-11-27-two-tiers-and-own-
// ai-key.md): the base tier (2.99) and the AI tier (5.99). The tier is read
// from the stored product ID; AI search needs an active row of the AI tier
// (`requireAiEntitlement`).
import { and, eq, isNotNull, isNull, lt, lte, ne, or, sql } from "drizzle-orm";
import { drizzle, type DrizzleD1Database } from "drizzle-orm/d1";
import { createMiddleware } from "hono/factory";
import { entitlements, type Entitlement } from "../db/schema.ts";
import { UNAUTHORIZED, type SessionVariables } from "./session.ts";

/** The base product, 2.99 a month: Settings, own sites, calendars, sync. No AI search. */
export const SUBSCRIPTION_PRODUCT_ID = "technology.artisan.seasign.monthly";
/** The AI product, 5.99 a month: everything in the base tier plus AI search. Same subscription group. */
export const AI_SUBSCRIPTION_PRODUCT_ID = "technology.artisan.seasign.ai.monthly";

/** What a subscription gives: `base` (no AI search) or `ai`. */
export type SubscriptionTier = "base" | "ai";

/** The tier of each product this API knows. Any other product ID has no tier and grants nothing. */
const PRODUCT_TIERS: Readonly<Record<string, SubscriptionTier>> = Object.freeze({
  [SUBSCRIPTION_PRODUCT_ID]: "base",
  [AI_SUBSCRIPTION_PRODUCT_ID]: "ai",
});

/** The tier of `productId`, or null for a product this API does not know (which is never active). */
export function tierOf(productId: unknown): SubscriptionTier | null {
  if (typeof productId !== "string" || !Object.hasOwn(PRODUCT_TIERS, productId)) return null;
  return PRODUCT_TIERS[productId] ?? null;
}

/**
 * Our words for a subscription's state, from Apple's status values 1 to 5
 * (App Store Server API `status`): active, expired, billing retry, billing
 * grace period, revoked. Only `active` grants anything.
 */
export const ENTITLEMENT_STATES = ["active", "expired", "billing_retry", "grace_period", "revoked"] as const;
export type EntitlementState = (typeof ENTITLEMENT_STATES)[number];

/** The only state that grants access. */
const SUBSCRIBED: EntitlementState = "active";

/**
 * The stored word for a subscription Apple marks `isUpgraded` (task 228): the
 * customer moved to another subscription in the group, which Apple names by
 * another original transaction ID, so this one grants nothing whatever status
 * Apple gives with it. Only a re-check writes it (the link route never links
 * an upgraded subscription). Not one of ENTITLEMENT_STATES, which are the
 * words the link route answers with; like any word but "active", never active.
 */
export const UPGRADED_STATE = "upgraded" as const;
/** Every word the record may hold. */
export const RECORDED_STATES = [...ENTITLEMENT_STATES, UPGRADED_STATE] as const;
export type RecordedState = (typeof RECORDED_STATES)[number];

/** Apple's `environment` values, in Apple's casing. */
export const APPLE_ENVIRONMENTS = ["Sandbox", "Production"] as const;
export type AppleEnvironment = (typeof APPLE_ENVIRONMENTS)[number];

/** What a paid route answers (403) when the user's subscription is not active. Fixed: it never says why or whose. */
export const SUBSCRIPTION_REQUIRED = { error: "subscription_required" as const, message: "This needs an active subscription" };

/**
 * What a paid route answers (503) when the subscription could not be read.
 * Not 403: the phone treats this as "cannot be checked" (its Unknown state,
 * AI off, no push to buy again) rather than as a lapse. Not a bare 500: the
 * answer is fixed and the route never ran. Either way nothing is allowed.
 */
export const ENTITLEMENT_UNAVAILABLE = { error: "entitlement_unavailable" as const, message: "The subscription could not be checked. Try again" };

/** What the AI gate answers (403) to an active subscription of the base tier. Fixed. */
export const AI_PLAN_REQUIRED = { error: "ai_plan_required" as const, message: "AI search is part of the AI plan" };

/** The columns the check reads. */
export type EntitlementCheckFields = Pick<Entitlement, "state" | "expiresAt" | "revokedAt" | "productId">;

/**
 * Times are whole Unix milliseconds. Anything outside this range is a
 * mistake in units (seconds, microseconds) or a bogus value, and is refused:
 * 1e12 is September 2001, 1e13 is the year 2286.
 */
const MIN_MS = 1e12;
const MAX_MS = 1e13;
/**
 * The earliest clock the check trusts (2020-09-13). A clock below it (0,
 * negative, or seconds) would make every expiry look ahead, so it is never
 * used to say "active".
 */
const MIN_CLOCK_MS = 1.6e12;
/** How far Apple's `signedDate` may be ahead of this server's clock (clocks differ a little). */
const SIGNED_AT_SKEW_MS = 5 * 60_000;

const isMsTime = (value: unknown): value is number => typeof value === "number" && Number.isInteger(value) && value >= MIN_MS && value < MAX_MS;

/** A clock reading the check may use: whole milliseconds, not before MIN_CLOCK_MS. */
const isUsableClock = (now: unknown): now is number => isMsTime(now) && now >= MIN_CLOCK_MS;

/**
 * True only when the product is one of the two this API knows, the state is
 * exactly "active", the expiry is a whole millisecond time later than `now`,
 * and there is no revocation. No row, an unknown product, any other state
 * (including one this build does not know), a missing or odd expiry, any
 * revocation value (anything but null), or a clock that is not milliseconds
 * after MIN_CLOCK_MS is false.
 */
export function isActive(row: EntitlementCheckFields | undefined, now: number): boolean {
  if (!row) return false;
  if (!isUsableClock(now)) return false;
  if (tierOf(row.productId) === null) return false;
  if (row.state !== SUBSCRIBED) return false;
  if (row.revokedAt !== null) return false;
  if (!isMsTime(row.expiresAt)) return false;
  return row.expiresAt > now;
}

/**
 * The loader's answer: active (with the row that makes it so and its tier),
 * inactive, or unreadable (a read error).
 */
export type EntitlementCheck = { status: "active"; entitlement: Entitlement; tier: SubscriptionTier } | { status: "inactive" } | { status: "unreadable" };

/**
 * Whether `userId` (the session's user ID, never client input) has an
 * active subscription at `now`, and of which tier. Active when any of the
 * user's rows passes `isActive` (a user who rebought under another Apple ID
 * has two, and an upgrade may leave a base row beside the AI one); the tier
 * is the highest among the rows that pass, so an expired AI row never lends
 * its tier to an active base row. Never throws: a D1 error, or a clock that
 * is not milliseconds after MIN_CLOCK_MS, is "unreadable", logged as a fixed
 * line with no user ID and no error text.
 */
export async function activeEntitlement(db: DrizzleD1Database, userId: string, now: number): Promise<EntitlementCheck> {
  // A clock that is not milliseconds means the state cannot be checked.
  if (!isUsableClock(now)) {
    console.error("entitlements: clock unusable");
    return { status: "unreadable" };
  }
  let rows: Entitlement[];
  try {
    rows = await db.select().from(entitlements).where(eq(entitlements.userId, userId));
  } catch {
    console.error("entitlements: read failed");
    return { status: "unreadable" };
  }
  // The query is already scoped; the second look keeps a wrong row from ever counting.
  const active = rows.filter((row) => row.userId === userId && isActive(row, now));
  const found = active.find((row) => tierOf(row.productId) === "ai") ?? active[0];
  const tier = found ? tierOf(found.productId) : null;
  return found && tier ? { status: "active", entitlement: found, tier } : { status: "inactive" };
}

/**
 * Facts about one subscription that the Apple work has ALREADY verified
 * (signature, bundle ID, environment). From Apple's decoded transaction and
 * renewal info, or the App Store Server API's status: originalTransactionId,
 * productId, environment, expiresDate, revocationDate, signedDate, and the
 * status mapped to our word. Times are Unix milliseconds.
 */
export type VerifiedSubscriptionFacts = {
  originalTransactionId: string;
  productId: string;
  environment: AppleEnvironment;
  /** Apple's status in our words, or "upgraded" when Apple marks the transaction isUpgraded (re-checks only). */
  state: RecordedState;
  expiresAt: number | null;
  revokedAt: number | null;
  signedAt: number;
  /**
   * The transaction's own signedDate, when it is earlier than `signedAt`
   * (which may come from later-signed renewal info). Facts without a
   * revocation replace a stored revocation only when this is later than the
   * stored signedAt (task 228). Defaults to `signedAt`.
   */
  transactionSignedAt?: number;
};

/**
 * stored: written. stale: facts signed before what is stored, or signed at
 * the same time and not more closed than what is stored; ignored.
 * other_account: this Apple subscription belongs to another account, nothing
 * changed. invalid: the facts are not well formed, nothing written.
 */
export type RecordOutcome = { outcome: "stored" | "stale" | "other_account" | "invalid" };

const isOptionalMsTime = (value: unknown): value is number | null => value === null || isMsTime(value);

function wellFormed(facts: VerifiedSubscriptionFacts, now: number): boolean {
  return (
    typeof facts.originalTransactionId === "string" &&
    facts.originalTransactionId.length > 0 &&
    facts.originalTransactionId.length <= 64 &&
    tierOf(facts.productId) !== null &&
    (APPLE_ENVIRONMENTS as readonly unknown[]).includes(facts.environment) &&
    (RECORDED_STATES as readonly unknown[]).includes(facts.state) &&
    isOptionalMsTime(facts.expiresAt) &&
    isOptionalMsTime(facts.revokedAt) &&
    isMsTime(facts.signedAt) &&
    (facts.transactionSignedAt === undefined || (isMsTime(facts.transactionSignedAt) && facts.transactionSignedAt <= facts.signedAt)) &&
    // A signedAt far ahead would pin the row: every later real fact would be stale.
    facts.signedAt <= now + SIGNED_AT_SKEW_MS
  );
}

/**
 * Record a subscription for `userId` from facts that have already been
 * verified against Apple (the link route, from Apple's status answer). Either
 * product is accepted. One statement, so two accounts racing
 * for one original transaction ID cannot both win:
 *
 * - a new original transaction ID is inserted for `userId`;
 * - an existing one is updated only when it already belongs to `userId` and
 *   the facts are signed later than what is stored, or signed at the same
 *   time and closing access (not active, or carrying a revocation) where the
 *   stored row is active or carries no revocation: a tie fails closed. An
 *   identical retry changes nothing. `user_id` is never changed, so a
 *   subscription never moves to another account.
 *
 * Refused as invalid, nothing written: times that are not whole Unix
 * milliseconds between 1e12 and 1e13, a signedAt more than five minutes
 * ahead of `now`, or a `now` that is not a usable clock.
 *
 * A D1 error (including a `userId` with no user row) is thrown to the caller
 * as the fixed Error "entitlements: write failed" with no cause (Drizzle's
 * own error carries the statement's values, the user and transaction IDs,
 * and Hono's default error handler would log it). The caller should answer
 * Apple with an error so Apple retries. The caller must
 * pass the session's user ID, or for a notification the owner found by the
 * original transaction ID; never an ID from the request body.
 */
export async function recordVerifiedSubscription(db: DrizzleD1Database, userId: string, facts: VerifiedSubscriptionFacts, now: number): Promise<RecordOutcome> {
  if (!isUsableClock(now) || !wellFormed(facts, now)) return { outcome: "invalid" };
  const values = {
    originalTransactionId: facts.originalTransactionId,
    userId,
    ...factColumns(facts, now),
  };
  try {
    const written = await db
      .insert(entitlements)
      .values(values)
      .onConflictDoUpdate({
        target: entitlements.originalTransactionId,
        set: factColumns(facts, now),
        setWhere: and(eq(entitlements.userId, userId), supersedes(facts)),
      })
      .returning({ userId: entitlements.userId });
    if (written.length > 0) return { outcome: "stored" };
    // Nothing written: the row exists and is either this user's (newer, or a
    // tie that would not close anything) or another account's. Apple has
    // still just answered about this user's row, so its confirmation time
    // moves when the answer agrees with it (task 228); scoped by the user ID
    // too, so another account's row is never touched.
    return { outcome: (await confirm(db, userId, facts, now)) === "absent" ? "other_account" : "stale" };
  } catch {
    throw new Error("entitlements: write failed");
  }
}

/** The columns a verified answer writes, the confirmation time included (task 228). */
function factColumns(facts: VerifiedSubscriptionFacts, now: number) {
  return {
    productId: facts.productId,
    environment: facts.environment,
    state: facts.state,
    expiresAt: facts.expiresAt,
    revokedAt: facts.revokedAt,
    signedAt: facts.signedAt,
    updatedAt: now,
    confirmedAt: now,
  };
}

/**
 * The condition under which `facts` replace a stored row: signed later, or
 * signed at the same time and closing access (not active, or carrying a
 * revocation) where the stored row is active or carries no revocation. A tie
 * fails closed. Facts without a revocation replace a stored revocation only
 * when their transaction itself was signed later than the stored row (task
 * 228, from task 227's review): renewal info re-signed later must not carry
 * an old, pre-revocation transaction over a refund.
 */
function supersedes(facts: VerifiedSubscriptionFacts) {
  const closesAccess = facts.state !== SUBSCRIBED || facts.revokedAt !== null;
  const carriesRevocation = facts.revokedAt !== null || facts.state === "revoked";
  const transactionSignedAt = facts.transactionSignedAt ?? facts.signedAt;
  return or(
    carriesRevocation
      ? lt(entitlements.signedAt, facts.signedAt)
      : and(
          lt(entitlements.signedAt, facts.signedAt),
          or(and(isNull(entitlements.revokedAt), ne(entitlements.state, "revoked")), lt(entitlements.signedAt, transactionSignedAt)),
        ),
    closesAccess ? and(eq(entitlements.signedAt, facts.signedAt), or(eq(entitlements.state, SUBSCRIBED), tieCloses(facts))) : sql`0`,
  );
}

/**
 * At an equal signedAt, besides any active row: facts carrying a revocation
 * replace a row that has none (task 228's review). A revocation date replaces
 * a row without one; Apple's status 5 with no date replaces a row that is
 * neither dated nor marked revoked, so a non-active row is closed too and a
 * later renewal-only bump cannot reopen it.
 */
function tieCloses(facts: VerifiedSubscriptionFacts) {
  if (facts.revokedAt !== null) return isNull(entitlements.revokedAt);
  if (facts.state === "revoked") return and(isNull(entitlements.revokedAt), ne(entitlements.state, "revoked"));
  return sql`0`;
}

/**
 * After an answer from Apple that did not replace `userId`'s row (it was not
 * newer): moves the row's confirmation time (never backwards) only when the
 * answer agrees with the row on state, product and revocation, or the row
 * already grants nothing. An older answer that is more closed than an active
 * row must not stand as Apple vouching for that row (task 228): the row
 * stays unconfirmed and the re-check reports it. An answer saying "active"
 * agrees only when its own facts would pass `isActive` at `now` (task 228's
 * review): an older "active" with a past or missing expiry, or with a
 * revocation, does not vouch for an active row. "absent": the user has no
 * such row.
 */
async function confirm(db: DrizzleD1Database, userId: string, facts: VerifiedSubscriptionFacts, now: number): Promise<"confirmed" | "disagrees" | "absent"> {
  const scope = and(eq(entitlements.originalTransactionId, facts.originalTransactionId), eq(entitlements.userId, userId));
  // Facts saying "active" vouch for a row only when they would grant access themselves.
  const factsVouch = facts.state !== SUBSCRIBED || isActive({ state: facts.state, expiresAt: facts.expiresAt, revokedAt: facts.revokedAt, productId: facts.productId }, now);
  const agrees = or(
    and(
      eq(entitlements.state, facts.state),
      eq(entitlements.productId, facts.productId),
      facts.revokedAt === null ? isNull(entitlements.revokedAt) : isNotNull(entitlements.revokedAt),
      factsVouch ? sql`1` : sql`0`,
    ),
    ne(entitlements.state, SUBSCRIBED),
    isNotNull(entitlements.revokedAt),
    isNull(entitlements.expiresAt),
    lte(entitlements.expiresAt, now),
  );
  const confirmed = await db
    .update(entitlements)
    .set({ confirmedAt: sql`max(coalesce(${entitlements.confirmedAt}, 0), ${now})` })
    .where(and(scope, agrees))
    .returning({ userId: entitlements.userId });
  if (confirmed.length > 0) return "confirmed";
  const own = await db.select({ userId: entitlements.userId }).from(entitlements).where(scope);
  return own.length > 0 ? "disagrees" : "absent";
}

/**
 * stored: written. stale: Apple's facts are not newer than the row but agree
 * with it, or the row already grants nothing (only the confirmation time
 * moved). unconfirmed: Apple's facts are older than the row and more closed
 * than it (another state, product or revocation on an active row); nothing
 * written, the row NOT confirmed. gone: the user has no such row any more
 * (the account was deleted, for example); nothing written. invalid: the facts
 * are not well formed; nothing written.
 */
export type RecheckOutcome = { outcome: "stored" | "stale" | "unconfirmed" | "gone" | "invalid" };

/**
 * Record what Apple answered on a re-check (task 228: a notification or
 * `refreshFromApple`) for a row `userId` ALREADY has. Update only: it never
 * inserts, so a subscription that Apple's answer lists but that is not
 * linked (it has not passed the link route's purchase-token check) is never
 * linked here. The same ordering as `recordVerifiedSubscription` (later
 * signedAt wins; a tie fails closed), and the confirmation time moves on
 * every answer that is stored or agrees with the row (see `confirm`). `userId` is the owner found by the
 * original transaction ID or the session's user, never request input. D1
 * errors are thrown as the fixed Error "entitlements: write failed".
 */
export async function recordRecheckedSubscription(db: DrizzleD1Database, userId: string, facts: VerifiedSubscriptionFacts, now: number): Promise<RecheckOutcome> {
  if (!isUsableClock(now) || !wellFormed(facts, now)) return { outcome: "invalid" };
  try {
    const written = await db
      .update(entitlements)
      .set(factColumns(facts, now))
      .where(and(eq(entitlements.originalTransactionId, facts.originalTransactionId), eq(entitlements.userId, userId), supersedes(facts)))
      .returning({ userId: entitlements.userId });
    if (written.length > 0) return { outcome: "stored" };
    const confirmed = await confirm(db, userId, facts, now);
    return { outcome: confirmed === "confirmed" ? "stale" : confirmed === "disagrees" ? "unconfirmed" : "gone" };
  } catch {
    throw new Error("entitlements: write failed");
  }
}

/**
 * The stored row of one Apple subscription, read only when it belongs to
 * `userId` (the session's user ID). Undefined when there is none or it is
 * another account's. D1 errors are thrown as the fixed
 * Error "entitlements: read failed" with no cause.
 */
export async function linkedSubscription(db: DrizzleD1Database, userId: string, originalTransactionId: string): Promise<Entitlement | undefined> {
  try {
    const rows = await db
      .select()
      .from(entitlements)
      .where(and(eq(entitlements.originalTransactionId, originalTransactionId), eq(entitlements.userId, userId)));
    return rows.find((row) => row.userId === userId);
  } catch {
    throw new Error("entitlements: read failed");
  }
}

/**
 * The middleware with an injected clock (Unix milliseconds). Mount it after
 * `requireSession`. Answers:
 * - 401 `unauthorized` when no session user is on the context (mounted
 *   without requireSession): refuse rather than guess;
 * - 403 `subscription_required` when the user's subscription is not active;
 * - 503 `entitlement_unavailable` when it could not be read (D1 error, or a
 *   clock that throws or is not milliseconds after MIN_CLOCK_MS).
 * The route runs only on "active", and with `tier: "ai"` only when the active
 * subscription is of the AI tier (otherwise 403 `ai_plan_required`). Every
 * answer is fixed and `no-store`, and the check reads only the session user's
 * rows.
 */
export function entitlementGate(clock: () => number, tier: SubscriptionTier = "base") {
  return createMiddleware<{ Bindings: CloudflareBindings; Variables: SessionVariables }>(async (c, next) => {
    const userId = c.get("userId");
    if (typeof userId !== "string" || userId.length === 0) {
      c.header("Cache-Control", "no-store");
      return c.json(UNAUTHORIZED, 401);
    }
    let check: EntitlementCheck;
    try {
      check = await activeEntitlement(drizzle(c.env.DB), userId, clock());
    } catch {
      console.error("entitlements: check failed");
      check = { status: "unreadable" };
    }
    if (check.status === "active" && (tier === "base" || check.tier === "ai")) {
      await next();
      return;
    }
    c.header("Cache-Control", "no-store");
    if (check.status === "unreadable") return c.json(ENTITLEMENT_UNAVAILABLE, 503);
    if (check.status === "active") return c.json(AI_PLAN_REQUIRED, 403);
    return c.json(SUBSCRIPTION_REQUIRED, 403);
  });
}

/** The gate later paid routes use: `route.post(path, requireSession, requireEntitlement, handler)`. Either tier passes. */
export const requireEntitlement = entitlementGate(() => Date.now());

/**
 * The gate for AI search (and anything else that costs the project money per
 * use): an active subscription of the AI tier. The hard rule: a base, lapsed,
 * unknown or unreadable subscription never passes.
 * `route.post(path, requireSession, requireAiEntitlement, handler)`.
 */
export const requireAiEntitlement = entitlementGate(() => Date.now(), "ai");
