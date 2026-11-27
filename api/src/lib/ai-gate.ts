// The gate in front of AI search (task 224; plan plans/2026-11-27-two-tiers-
// and-own-ai-key.md, "The hard rule, restated").
//
// THE HARD RULE (memory/decisions/2026-11-24-subscription-gate-and-ai-lapse-
// rule.md): no AI on a subscription that is not active, ever. AI search spends
// the project's own money, so this gate lets a search through only when the
// session's account has an entitlement that is active, is the AI product, and
// was confirmed with Apple within the last hour. Every doubt is a refusal:
// a clock that cannot be used, missing App Store secrets, a record that cannot
// be read, Apple unreachable or not confirming a row, the per-account budget
// of calls to Apple spent.
//
// Before deciding it re-asks Apple (refreshFromApple, task 228) about:
// - every row of the account last confirmed more than an hour ago, or never;
// - a row that still says "active" but whose expiry has passed since Apple
//   last confirmed it, so a lost renewal notification does not lock out a
//   payer. Once Apple has answered, its confirmation time is later than its
//   expiry, so the same row is not asked about again until the hour passes.
// An account with no rows, or whose rows are all fresh and not newly expired,
// costs no call to Apple.
//
// Then it decides per row, from the rows read back (scoped by the session's
// user ID), never from the refresh's outcome (task 228's review): a search
// passes when at least one of the account's rows is active by `isActive`, is
// the AI product, and has a confirmation from Apple in [now - 1 hour, now].
// A row Apple could not confirm simply does not count, so one dead row (Apple
// no longer knowing it, say) does not lock out a payer whose other row is
// confirmed. With no such row: 503 when the re-check failed and a row it
// asked about is still unconfirmed (Apple unreachable: the state is unknown,
// not a lapse); otherwise 403.
//
// It never throws and never logs the user ID or any error's text.
import { drizzle } from "drizzle-orm/d1";
import { eq } from "drizzle-orm";
import { entitlements } from "../db/schema.ts";
import { refreshFromApple } from "./apple-recheck.ts";
import { appStoreConfig } from "./appstore.ts";
import { AI_PLAN_REQUIRED, ENTITLEMENT_UNAVAILABLE, SUBSCRIPTION_REQUIRED, isActive, tierOf } from "./entitlements.ts";

/** How long a confirmation from Apple counts before AI search re-asks (the plan's hour). */
export const AI_CONFIRMATION_MAX_AGE_MS = 60 * 60 * 1000;

/**
 * The earliest and latest clocks the gate uses (2020-09-13 and 2286): the
 * same bounds as the entitlement check. Outside them, or not whole
 * milliseconds, the gate refuses.
 */
const MIN_CLOCK_MS = 1.6e12;
const MAX_CLOCK_MS = 1e13;
export const isUsableClock = (now: unknown): now is number => typeof now === "number" && Number.isInteger(now) && now >= MIN_CLOCK_MS && now < MAX_CLOCK_MS;

export type AiGateRefusal =
  | { status: 403; body: typeof SUBSCRIPTION_REQUIRED | typeof AI_PLAN_REQUIRED }
  | { status: 503; body: typeof ENTITLEMENT_UNAVAILABLE };

export type AiGateOutcome = { allowed: true } | { allowed: false; refusal: AiGateRefusal };

const unavailable = (): AiGateOutcome => ({ allowed: false, refusal: { status: 503, body: ENTITLEMENT_UNAVAILABLE } });

/**
 * Whether `userId` (the session's user ID, never client input) may run an AI
 * search at `now`. Allowed only when, after any re-check with Apple, one of
 * the user's rows is active, of the AI product, and confirmed with Apple in
 * [now - 1 hour, now]. Refusals: 403 subscription_required (no
 * active subscription), 403 ai_plan_required (active, base tier), 503
 * entitlement_unavailable (anything that could not be checked).
 */
export async function aiSearchAllowed(env: CloudflareBindings, userId: string, now: number): Promise<AiGateOutcome> {
  if (!isUsableClock(now)) {
    console.error("ai-gate: clock unusable");
    return unavailable();
  }
  // Without the App Store secrets the record cannot be confirmed with Apple.
  const config = appStoreConfig(env);
  if (!config) {
    console.error("ai-gate: App Store Server API secrets are not set");
    return unavailable();
  }
  const db = drizzle(env.DB);
  const readRows = async () =>
    (
      await db
        .select({
          userId: entitlements.userId,
          productId: entitlements.productId,
          state: entitlements.state,
          expiresAt: entitlements.expiresAt,
          revokedAt: entitlements.revokedAt,
          confirmedAt: entitlements.confirmedAt,
        })
        .from(entitlements)
        .where(eq(entitlements.userId, userId))
    ).filter((row) => row.userId === userId);

  let rows: Awaited<ReturnType<typeof readRows>>;
  // Rows confirmed before this time are asked about again.
  let confirmedBefore = now - AI_CONFIRMATION_MAX_AGE_MS;
  let recheckFailed = false;
  try {
    rows = await readRows();
    for (const row of rows) {
      const lapsedSinceConfirmed =
        row.state === "active" && row.revokedAt === null && typeof row.expiresAt === "number" && row.expiresAt <= now && (row.confirmedAt === null || row.confirmedAt < row.expiresAt);
      if (lapsedSinceConfirmed) confirmedBefore = Math.max(confirmedBefore, row.expiresAt as number);
    }
    if (rows.some((row) => row.confirmedAt === null || row.confirmedAt < confirmedBefore)) {
      const refreshed = await refreshFromApple(db, config, userId, now, { confirmedBefore, limiter: env.RATE_LIMIT_APPLE_USER });
      // Not proof of anything: the decision below reads the rows back.
      recheckFailed = refreshed.outcome !== "refreshed";
      rows = await readRows();
    }
  } catch {
    console.error("ai-gate: reading the record failed");
    return unavailable();
  }

  const confirmedWithinTheHour = (confirmedAt: number | null) => typeof confirmedAt === "number" && confirmedAt >= now - AI_CONFIRMATION_MAX_AGE_MS && confirmedAt <= now;
  const activeAi = rows.filter((row) => isActive(row, now) && tierOf(row.productId) === "ai");
  if (activeAi.some((row) => confirmedWithinTheHour(row.confirmedAt))) return { allowed: true };

  if (recheckFailed && rows.some((row) => row.confirmedAt === null || row.confirmedAt < confirmedBefore)) {
    console.warn("ai-gate: could not confirm the subscription with Apple; refused");
    return unavailable();
  }
  if (activeAi.length > 0) {
    // An active AI row without Apple's word from the last hour (a confirmation time ahead of this clock, say).
    console.warn("ai-gate: the subscription is not confirmed with Apple within the hour; refused");
    return unavailable();
  }
  if (rows.some((row) => isActive(row, now))) return { allowed: false, refusal: { status: 403, body: AI_PLAN_REQUIRED } };
  return { allowed: false, refusal: { status: 403, body: SUBSCRIPTION_REQUIRED } };
}
