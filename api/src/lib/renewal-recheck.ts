// Before a paid route refuses a subscription that looks lapsed, ask Apple once
// (task 222; the lead's note on task 222, and task 228's refreshFromApple).
//
// A renewal is recorded when Apple's notification arrives. If that
// notification is lost, the stored row still says "active" with last
// period's expiry, and `requireEntitlement` would refuse a payer. So this
// middleware runs between `requireSession` and `requireEntitlement`:
//
//   route.post(path, requireSession, recheckLapsedRenewal, requireEntitlement, handler)
//
// It asks Apple only when ALL of these hold, so an account with no rows, an
// active row, or only closed rows (expired, revoked, billing retry...) costs
// no call:
//   - no row of the account is active now (`isActive`);
//   - some row "looks lapsed": state "active", no revocation, its expiry has
//     passed, and Apple has not confirmed it since that expiry, or did but
//     more than STAMP_MAX_AGE_MS (24 hours) ago (`looksLapsedSinceConfirmed`;
//     the AI gate in src/lib/ai-gate.ts uses the first half, and its hourly
//     re-check covers the second).
// Then `refreshFromApple` re-asks Apple for those rows, with the per-account
// limiter (RATE_LIMIT_APPLE_USER), and records Apple's answer. A renewal
// becomes an active row and `requireEntitlement` lets the request through; a
// lapse becomes a closed row and it answers 403. Once Apple has answered, the
// row's confirmation time is later than its expiry, so it is not asked about
// again for a day. That includes Apple answering explicitly that it does not
// know the row (404 TransactionIdNotFoundError or 400
// InvalidTransactionIdError, task 233): the row is past its expiry, so it
// already grants nothing, and refreshFromApple moves only its confirmation
// time (a "stamp"); it then no longer looks lapsed, and requireEntitlement
// answers 403 instead of a 503 and a call to Apple on every request. Once the
// stamp is 24 hours old the row looks lapsed again and is asked about again,
// so a payer stamped by mistake recovers within a day. A later link or answer
// from Apple supersedes it at any time, as usual. Any other answer that does
// not confirm the row (left out, empty, refused by the record) stamps nothing
// and is the 503 below.
//
// THE HARD RULE (memory/decisions/2026-11-24-subscription-gate-and-ai-lapse-
// rule.md): this grants nothing itself. It only refreshes the record; the
// decision stays with `requireEntitlement`, which reads the rows again. When
// Apple cannot be asked or gives no answer (unreachable, failing, the App
// Store secrets missing, the account's budget of calls spent) and a row still
// looks lapsed, the answer
// is 503 entitlement_unavailable: the state is unknown, not a lapse, and the
// phone treats it as its Unknown state. A D1 error is the same 503. Never
// logs the user ID or any error's text.
import { eq } from "drizzle-orm";
import { drizzle } from "drizzle-orm/d1";
import { createMiddleware } from "hono/factory";
import { entitlements, type Entitlement } from "../db/schema.ts";
import { STAMP_MAX_AGE_MS, refreshFromApple } from "./apple-recheck.ts";
import { appStoreConfig } from "./appstore.ts";
import { ENTITLEMENT_UNAVAILABLE, isActive } from "./entitlements.ts";
import { UNAUTHORIZED, type SessionVariables } from "./session.ts";

type LapseFields = Pick<Entitlement, "state" | "revokedAt" | "expiresAt" | "confirmedAt">;

/**
 * True for a row that still says "active", carries no revocation, whose
 * expiry is at or before `now`, and which Apple has not confirmed since that
 * expiry (the shape a lost renewal notification leaves behind), or whose
 * last confirmation is more than STAMP_MAX_AGE_MS old (a stamp that has
 * lapsed, task 233).
 */
export function looksLapsedSinceConfirmed(row: LapseFields, now: number): boolean {
  return (
    row.state === "active" &&
    row.revokedAt === null &&
    typeof row.expiresAt === "number" &&
    row.expiresAt <= now &&
    (row.confirmedAt === null || row.confirmedAt < row.expiresAt || row.confirmedAt < now - STAMP_MAX_AGE_MS)
  );
}

/** For a row that looks lapsed: refreshFromApple's `confirmedBefore` that makes it due (its expiry, or for a lapsed stamp the stamp's age limit). */
function dueBefore(row: LapseFields, now: number): number {
  const expiresAt = row.expiresAt as number;
  return row.confirmedAt === null || row.confirmedAt < expiresAt ? expiresAt : now - STAMP_MAX_AGE_MS;
}

/** The middleware with an injected clock (Unix ms). Mount after requireSession and before requireEntitlement. */
export function lapsedRenewalRecheck(clock: () => number) {
  return createMiddleware<{ Bindings: CloudflareBindings; Variables: SessionVariables }>(async (c, next) => {
    const userId = c.get("userId");
    if (typeof userId !== "string" || userId.length === 0) return c.json(UNAUTHORIZED, 401, { "cache-control": "no-store" });
    const unavailable = () => c.json(ENTITLEMENT_UNAVAILABLE, 503, { "cache-control": "no-store" });
    let now: number;
    try {
      now = clock();
    } catch {
      console.error("renewal-recheck: clock failed");
      return unavailable();
    }
    // An unusable clock is left to requireEntitlement, which refuses it with the same 503.
    if (!Number.isInteger(now) || now < 1.6e12 || now >= 1e13) return next();
    const db = drizzle(c.env.DB);
    const readRows = async () =>
      (
        await db
          .select({ userId: entitlements.userId, productId: entitlements.productId, state: entitlements.state, expiresAt: entitlements.expiresAt, revokedAt: entitlements.revokedAt, confirmedAt: entitlements.confirmedAt })
          .from(entitlements)
          .where(eq(entitlements.userId, userId))
      ).filter((row) => row.userId === userId);
    // Decided inside the try; next() is called outside it, so nothing the route throws is taken for a D1 error.
    let refuse = false;
    try {
      const rows = await readRows();
      const lapsed = rows.some((row) => isActive(row, now)) ? [] : rows.filter((row) => looksLapsedSinceConfirmed(row, now));
      if (lapsed.length > 0) {
        // Ask about every row confirmed before the latest of those thresholds (or never), so each lapsed-looking row is due.
        const confirmedBefore = Math.max(...lapsed.map((row) => dueBefore(row, now)));
        const refreshed = await refreshFromApple(db, appStoreConfig(c.env), userId, now, { confirmedBefore, limiter: c.env.RATE_LIMIT_APPLE_USER });
        if (refreshed.outcome !== "refreshed") {
          const after = await readRows();
          refuse = !after.some((row) => isActive(row, now)) && after.some((row) => looksLapsedSinceConfirmed(row, now));
        }
      }
    } catch {
      console.error("renewal-recheck: reading the record failed");
      return unavailable();
    }
    if (refuse) {
      console.warn("renewal-recheck: could not confirm a lapsed-looking subscription with Apple; answered 503");
      return unavailable();
    }
    return next();
  });
}

/** The real-clock middleware for paid routes. */
export const recheckLapsedRenewal = lapsedRenewalRecheck(() => Date.now());
