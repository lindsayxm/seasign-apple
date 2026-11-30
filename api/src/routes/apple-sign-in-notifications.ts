import { Hono, type Context } from "hono";
import { SESSION_ENDING_EVENTS, verifyAppleSignInNotice } from "../lib/apple-sign-in-notice.ts";

// POST /v1/apple/sign-in-notifications: Sign in with Apple server-to-server
// notifications (task 232). A plain Hono route, not in the OpenAPI spec: only
// Apple calls it. Its URL is set by the user in the App ID's Sign in with
// Apple settings (Certificates, Identifiers & Profiles), as
// https://<the API's host>/v1/apple/sign-in-notifications.
//
// The user's decision of 2026-11-30: when a person stops using Sign in with
// Apple for Seasign (`consent-revoked`) or deletes their Apple Account
// (`account-deleted`), their sessions end. Their account, synced data and
// subscription records stay; the phone gets 401 on its next request and asks
// them to sign in again. `email-enabled`, `email-disabled` and any other
// type are received and ignored (this server sends no email).
//
// Nothing in the body is trusted until the whole token is verified
// (src/lib/apple-sign-in-notice.ts: RS256 only, Apple's key by kid, issuer,
// audience = APPLE_APP_BUNDLE_ID). Whose sessions: the account whose Apple
// `sub` is the verified token's `sub`, and nothing else.
//
// Which sessions: those created before the notice was issued (created_at
// earlier than the end of the second of its `iat`). A session made after it,
// by signing in again, survives a late or repeated delivery of the same
// notice (the token has no `exp`, so a replay must not sign out someone who
// came back). `iat` is used, not `event_time`, whose unit Apple's page does
// not pin down.
//
// One statement, run the same way whether or not an account has that `sub`,
// so the answer and its timing do not say which accounts exist:
//   DELETE FROM session WHERE created_at < ? AND user_id IN
//     (SELECT user_id FROM account WHERE provider_id = 'apple' AND account_id = ?)
//
// Answers, all fixed, Cache-Control: no-store:
// - 200 {"received": true}: every verified notice, whatever its type and
//   whether or not the account exists.
// - 400 {"error": "invalid_notification"}: not a notice signed by Apple for
//   this app (unreadable, wrong algorithm, unknown key, bad signature,
//   another issuer or audience). Also app.ts's 400 for a body over 64 KB.
// - 429 rate_limited: the per-address limit, shared with App Store Server
//   Notifications (RATE_LIMITS.appleNotify; both are Apple's servers).
// - 503 {"error": "unavailable"}: Apple's key list could not be read, or the
//   database failed. Nothing was decided; Apple may send it again.
//
// Log lines are fixed text: never the payload, the sub or a user ID.

export const APPLE_SIGN_IN_NOTIFICATIONS_PATH = "/v1/apple/sign-in-notifications";

const RECEIVED = { received: true as const };
const INVALID = { error: "invalid_notification" as const, message: "Not a valid notification" };
const UNAVAILABLE = { error: "unavailable" as const, message: "Try again later" };

export const appleSignInNotifications = new Hono<{ Bindings: CloudflareBindings }>();

async function handle(c: Context<{ Bindings: CloudflareBindings }>): Promise<Response> {
  c.header("Cache-Control", "no-store");
  const bundleId = typeof c.env.APPLE_APP_BUNDLE_ID === "string" ? c.env.APPLE_APP_BUNDLE_ID.trim() : "";
  if (!bundleId) {
    console.error("apple-sign-in-notify: APPLE_APP_BUNDLE_ID is not set");
    return c.json(UNAVAILABLE, 503);
  }
  const check = await verifyAppleSignInNotice(await c.req.text(), bundleId);
  if (check.outcome === "unavailable") return c.json(UNAVAILABLE, 503);
  if (check.outcome === "invalid") {
    console.warn("apple-sign-in-notify: not a valid notice; refused");
    return c.json(INVALID, 400);
  }
  const { notice } = check;
  if (!SESSION_ENDING_EVENTS.has(notice.type) || notice.sub === null) return c.json(RECEIVED, 200);
  // Sessions created before the end of the notice's second; never in the future.
  const cutoff = Math.min((Math.floor(notice.issuedAt) + 1) * 1000, Date.now() + 1);
  try {
    await c.env.DB.prepare(
      "DELETE FROM session WHERE created_at < ?1 AND user_id IN (SELECT user_id FROM account WHERE provider_id = 'apple' AND account_id = ?2)",
    )
      .bind(cutoff, notice.sub)
      .run();
  } catch {
    console.error("apple-sign-in-notify: database failed; sessions not ended");
    return c.json(UNAVAILABLE, 503);
  }
  return c.json(RECEIVED, 200);
}

appleSignInNotifications.post(APPLE_SIGN_IN_NOTIFICATIONS_PATH, async (c) => {
  try {
    return await handle(c);
  } catch {
    console.error("apple-sign-in-notify: unexpected error");
    c.header("Cache-Control", "no-store");
    return c.json(UNAVAILABLE, 503);
  }
});
