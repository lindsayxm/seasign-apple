import { eq } from "drizzle-orm";
import { drizzle } from "drizzle-orm/d1";
import { Hono, type Context } from "hono";
import { entitlements } from "../db/schema.ts";
import { APPLE_CHECK_LIMITS, refreshFromApple, withinAppleLimit } from "../lib/apple-recheck.ts";
import { TRANSACTION_ID_PATTERN, appStoreConfig, jwsPayload } from "../lib/appstore.ts";
import { RATE_LIMITED } from "../lib/rate-limit.ts";

// App Store Server Notifications V2 (task 228; plan plans/2026-11-27-two-
// tiers-and-own-ai-key.md, "How the server checks a subscription", item 7).
//
// Apple POSTs `{"signedPayload": "<JWS>"}`. The notification is only a
// signal: its content is never trusted and its signatures are not checked.
// The payload is decoded only to read one original transaction ID (from
// `data.signedTransactionInfo`, or `data.signedRenewalInfo` when there is no
// transaction). When that ID is already linked to an account, the Worker asks
// Apple for the subscription's current status (src/lib/apple-recheck.ts) and
// records Apple's answer; the notification type, status, dates and products
// it carries are ignored. An ID that is not linked is answered 200 and
// dropped, and Apple is not called for it, so the endpoint cannot be used to
// make the Worker ask Apple about arbitrary IDs.
//
// Apple's pages (read 2026-11-27 with sosumi): responseBodyV2 {signedPayload};
// responseBodyV2DecodedPayload {notificationType, subtype, data | summary |
// appData | externalPurchaseToken | unclaimInfo, version, signedDate,
// notificationUUID}; data {appAppleId, bundleId, bundleVersion, environment,
// signedTransactionInfo, signedRenewalInfo, status}; the original
// transaction ID is in the decoded JWSTransactionDecodedPayload (and in the
// renewal info). "Responding to App Store Server Notifications": 200 to 206
// is success; "Send HTTP 50x or 40x to have the App Store retry"; version 2
// retries five times, at 1, 12, 24, 48 and 72 hours after the previous
// attempt, in production only (the sandbox sends once).
//
// Answers, all fixed:
// - 200 {"received": true}: the same for a linked ID whose answer from Apple
//   was recorded, an ID that is not linked, and a body with no readable ID
//   (Apple's TEST notification, a summary, anything forged or malformed), so
//   the answer does not say whether an ID is linked.
// - 429 rate_limited: the per-address limit (app.ts), or the per-subscription
//   limit below. Apple retries.
// - 503 unavailable: the App Store secrets are missing (for every request, so
//   it says nothing about IDs), the database failed, the global budget of
//   calls to Apple is spent, or Apple could not confirm the subscription
//   (unreachable, failing, not found, an answer that is not ours). Nothing is
//   written; Apple retries.
// - 400 invalid_request: a body over the 64 KB limit (app.ts). Apple's
//   notifications are far smaller (three JWS with their certificate chains,
//   about 25 KB).
//
// What a forged notification can do: name an ID. For an ID that is not
// linked: one D1 read by primary key. For a linked ID: one App Store Server
// API request, which records Apple's own answer (the same thing Apple's real
// notification would cause). Limits on the second (APPLE_CHECK_LIMITS in
// src/lib/apple-recheck.ts):
// - per subscription: 5 a minute for one original transaction ID, counted
//   for EVERY readable ID before the database is read, so a refusal (429,
//   which Apple retries) is the same whether or not the ID is linked;
// - all calls to Apple from this route: 300 a minute, counted only before an
//   actual call (Apple's own limit for Get All Subscription Statuses is 50 a
//   second per app in production and 5 in the sandbox, enforced hourly).
// The per-account limit (APPLE_CHECK_LIMITS.perUser) is not used here: a
// forger who knows an account's IDs could otherwise spend that account's
// budget and make its own re-check before AI search fail.
// Residual, reported to the lead: only a linked ID can get the 503 of a
// failing Apple or a spent global budget, and a linked ID's answer takes the
// time of a call to Apple; an attacker who already knows original
// transaction IDs can tell linked ones that way.
//
// Log lines are fixed text: never the payload, a transaction ID or a user ID.

export const APPLE_NOTIFICATIONS_PATH = "/v1/apple/notifications";
export { APPLE_CHECK_LIMITS };

const RECEIVED = { received: true as const };
const UNAVAILABLE = { error: "unavailable" as const, message: "Try again later" };

export const appleNotifications = new Hono<{ Bindings: CloudflareBindings }>();

const isObject = (value: unknown): value is Record<string, unknown> => typeof value === "object" && value !== null && !Array.isArray(value);

/** The original transaction ID a notification names, or null. Nothing else in it is read. */
export function notifiedTransactionId(text: string): string | null {
  let body: unknown;
  try {
    body = JSON.parse(text);
  } catch {
    return null;
  }
  if (!isObject(body)) return null;
  const payload = jwsPayload(body.signedPayload);
  if (!payload || !isObject(payload.data)) return null;
  for (const field of ["signedTransactionInfo", "signedRenewalInfo"] as const) {
    const id = jwsPayload(payload.data[field])?.originalTransactionId;
    if (typeof id === "string" && TRANSACTION_ID_PATTERN.test(id)) return id;
  }
  return null;
}

async function handle(c: Context<{ Bindings: CloudflareBindings }>): Promise<Response> {
  c.header("Cache-Control", "no-store");
  // Checked first, for every request: missing secrets say nothing about IDs.
  const config = appStoreConfig(c.env);
  if (!config) {
    console.error("apple-notify: App Store Server API secrets are not set");
    return c.json(UNAVAILABLE, 503);
  }
  const id = notifiedTransactionId(await c.req.text());
  if (id === null) {
    console.warn("apple-notify: no original transaction ID; dropped");
    return c.json(RECEIVED, 200);
  }
  if (!(await withinAppleLimit(c.env, APPLE_CHECK_LIMITS.perSubscription, `otid:${id}`))) {
    c.header("Retry-After", String(APPLE_CHECK_LIMITS.perSubscription.period));
    return c.json(RATE_LIMITED, 429);
  }
  const db = drizzle(c.env.DB);
  let owner: string | undefined;
  try {
    const rows = await db.select({ userId: entitlements.userId }).from(entitlements).where(eq(entitlements.originalTransactionId, id));
    owner = rows[0]?.userId;
  } catch {
    console.error("apple-notify: reading the record failed");
    return c.json(UNAVAILABLE, 503);
  }
  if (owner === undefined) {
    console.warn("apple-notify: not a linked subscription; dropped");
    return c.json(RECEIVED, 200);
  }
  if (!(await withinAppleLimit(c.env, APPLE_CHECK_LIMITS.all, "all"))) {
    console.error("apple-notify: the budget of calls to Apple is spent");
    return c.json(UNAVAILABLE, 503);
  }
  const refreshed = await refreshFromApple(db, config, owner, Date.now(), { originalTransactionId: id });
  if (refreshed.outcome !== "refreshed") return c.json(UNAVAILABLE, 503);
  return c.json(RECEIVED, 200);
}

appleNotifications.post(APPLE_NOTIFICATIONS_PATH, async (c) => {
  try {
    return await handle(c);
  } catch {
    console.error("apple-notify: unexpected error");
    c.header("Cache-Control", "no-store");
    return c.json(UNAVAILABLE, 503);
  }
});
