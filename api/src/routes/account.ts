// DELETE /v1/account: deletes the signed-in person's account (task 223; App
// Store Review Guideline 5.1.1(v); plan plans/2026-11-24-account-and-
// subscription.md, phase B4; the lead's decisions of 2026-11-27 in the task).
//
// Whose account: the session's user ID, and nothing else. No input chooses
// it. A valid session is enough: no subscription is needed, so a lapsed or
// free-again person can delete.
//
// What goes, in ONE D1 batch (a batch is one SQL transaction: a failed
// statement rolls the whole batch back,
// https://developers.cloudflare.com/d1/worker-api/d1-database/#batch):
//   1. expired AI-use marks are cleared, and a mark is written for each of
//      the account's subscriptions and each day (today, yesterday) on which
//      it has an ai_searches row (src/lib/ai-use-marks.ts). They name no
//      person (keyed hash of the transaction ID and day) and live two days.
//   2. the calling phone's Google watch channels, when it sends its APNs
//      device token (a channel row holds no user ID, so only the phone can
//      name its own; the same thing POST /v1/google/unwatch does).
//   3. the user row. Its foreign keys cascade to session, account,
//      entitlements, ai_searches and the six sync tables, and the account
//      row goes in the same statement as the user row.
//   4. each of those tables again by user_id, explicitly, as a backstop in
//      case foreign keys were ever not enforced. After step 3 they find
//      nothing.
// The user row goes before any child, so even outside a transaction no
// point could leave a user row without its account row (task 13's
// invariant); inside one, a failure anywhere leaves everything as it was
// (test: a trigger that aborts the last statement), and the phone may retry
// with the same session. A batch error can also mean the batch committed and
// only D1's answer was lost (task 234), so the 503 never says nothing was
// deleted: a retry then gets 401, which means the account is gone.
//
// Kept on purpose: the marks of used Apple identity tokens in
// `verification` (task 226). They hold no user ID and only a hash of a
// token, and they are what stops a replay of a token from the last 65
// minutes from making the account again after this deletion.
//
// After the batch commits (never before, so a failed deletion spends
// nothing): Sign in with Apple is revoked with the fresh authorization code
// the phone sends, if it sends one and the server has the Sign in with Apple
// key (src/lib/apple-revoke.ts), and the deleted channels are stopped at
// Google with the phone's Google token, if sent. Both are best effort and
// never undo or block the deletion; the answer says whether Apple confirmed.
// They run as one task handed to waitUntil, so a phone that disconnects does
// not cut them short.
//
// The Apple subscription itself is Apple's: deleting the account does not
// cancel it. `subscriptionMayRenew` tells the phone whether the account held
// a subscription that may still renew, so it can point to Manage
// Subscriptions.
//
// The three optional headers are never a reason to refuse: one that is
// missing or of the wrong shape is ignored. They are headers, not a body,
// because a DELETE's body has no defined meaning (RFC 9110) and OpenAPI
// 3.0.3 does not describe one. Nothing of them is logged or echoed. A body
// is never read; one over the 64 KB cap is refused by app.ts (400) before
// the session is checked.
import { OpenAPIHono, createRoute, z } from "@hono/zod-openapi";
import { HTTPException } from "hono/http-exception";
import { markStatements } from "../lib/ai-use-marks.ts";
import { revokeAppleAccess, signInWithAppleConfig, type RevokeOutcome } from "../lib/apple-revoke.ts";
import { RATE_LIMITED, retryAfterHeader } from "../lib/rate-limit.ts";
import { requireSession, type SessionVariables } from "../lib/session.ts";
import { isDeviceToken, stopChannels } from "./google-push.ts";

/** Apple's authorization codes are short; anything outside this is not one and is ignored. */
const MAX_CODE_LENGTH = 1024;
const CODE_PATTERN = /^[\x21-\x7e]+$/;
/** The Google token's shape, as in src/routes/google.ts. */
const GOOGLE_TOKEN_PATTERN = /^[A-Za-z0-9\-._~+/]+=*$/;
const MIN_GOOGLE_TOKEN_LENGTH = 16;
const MAX_GOOGLE_TOKEN_LENGTH = 2048;

/** Entitlement states that can no longer renew; any other (active, grace, billing retry, unknown) may. */
const CLOSED_STATES = new Set(["expired", "revoked", "upgraded"]);

/** Every table that holds rows keyed by the user's ID, deleted explicitly after the user row (step 4). */
export const USER_TABLES = [
  "session",
  "account",
  "entitlements",
  "ai_searches",
  "sync_state",
  "sync_settings",
  "sync_calendar_links",
  "sync_sites",
  "sync_saved_items",
  "sync_list_items",
  "sync_listen_links",
] as const;

const AccountDeleteHeadersSchema = z.object({
  "x-apple-authorization-code": z.string().optional().openapi({
    description:
      "Optional. The authorization code from a Sign in with Apple request made for this deletion (ASAuthorizationAppleIDCredential.authorizationCode as UTF-8 text). Apple's codes are single use and short-lived, so ask just before deleting. The server exchanges it and revokes the app's Sign in with Apple access; it is never stored or logged. Missing or not 1 to 1024 printable ASCII characters: ignored, and appleAccessRevoked is false",
    example: "c1a2b3c4d5e6f.0.abcd.EXAMPLE-not-real",
  }),
  "x-device-token": z.string().optional().openapi({
    description:
      "Optional. This phone's APNs device token in hex, as sent to /v1/google/watch: its Google watch channels are deleted with the account. Missing or of the wrong shape: ignored",
    example: "00fc13adff785122b4ad28809a3420982341241421348097878e577c991de8f0",
  }),
  "x-google-token": z.string().optional().openapi({
    description: "Optional. The user's Google access token, used only to stop this phone's channels at Google; never stored or logged. Missing or of the wrong shape: the channels are deleted here and end at Google by themselves within 7 days",
    example: "ya29.example-token-not-real",
  }),
});

const AccountDeletedSchema = z
  .object({
    deleted: z.boolean().openapi({ description: "Always true: the account and everything stored with it are gone, every session of it included" }),
    appleAccessRevoked: z.boolean().openapi({
      description:
        "True when Apple confirmed that the app's Sign in with Apple access was revoked. False when no authorization code was sent, the server cannot revoke, or Apple refused or failed: then show the person how to remove Seasign under Settings > Apple Account > Sign in with Apple",
    }),
    subscriptionMayRenew: z.boolean().openapi({
      description:
        "True when the account held an App Store subscription that may still renew. Deleting the account does not cancel it: tell the person to cancel it in the App Store's Manage Subscriptions",
    }),
  })
  .openapi("AccountDeleted");

const ERROR_CODES = ["invalid_request", "unauthorized", "rate_limited", "internal_error", "auth_unavailable", "deletion_unavailable"] as const;

const AccountErrorSchema = z
  .object({
    error: z.enum(ERROR_CODES).openapi({ description: "Machine-readable reason" }),
    message: z.string().openapi({ description: "Fixed human-readable text for the code" }),
  })
  .openapi("AccountError");

const errorResponse = (description: string) => ({ description, content: { "application/json": { schema: AccountErrorSchema } } });

const deleteAccount = createRoute({
  method: "delete",
  path: "/v1/account",
  operationId: "deleteAccount",
  summary: "Delete the signed-in account and everything stored with it",
  description:
    "Needs a session: `Authorization: Bearer <token>` from sign-in; no subscription is needed. Deletes the account, every session of it, its subscription records, synced data and AI search results, at once. The App Store subscription is not cancelled (see subscriptionMayRenew). After a 200 every request with this account's sessions is 401; a retry after a lost answer is therefore 401 too, which means the account is gone",
  security: [{ bearerAuth: [] }],
  middleware: [requireSession] as const,
  request: { headers: AccountDeleteHeadersSchema },
  responses: {
    200: { description: "The account is deleted", content: { "application/json": { schema: AccountDeletedSchema } } },
    400: errorResponse("invalid_request: a request body over 64 KB (the API's cap on every /v1 route, checked before the session); nothing was deleted. The route reads no body: send none"),
    401: errorResponse("unauthorized: no session, or one that has ended (also after the account was deleted); sign in again"),
    429: { ...errorResponse("rate_limited: too many requests from this network"), headers: retryAfterHeader(true) },
    500: errorResponse("internal_error: something went wrong in the API"),
    503: errorResponse(
      "auth_unavailable: accounts are not set up on this server, or the session could not be checked; try again. deletion_unavailable: a storage error, so the deletion is not confirmed: usually nothing was deleted, but the deletion may have gone through with only its answer lost. Try again with the same session; a 401 then means the account is gone",
    ),
  },
});

const DELETION_UNAVAILABLE = { error: "deletion_unavailable" as const, message: "We could not confirm that your account was deleted. Try again; if you are then asked to sign in, it was deleted" };
const INTERNAL_ERROR = { error: "internal_error" as const, message: "Something went wrong" };
const UNAUTHORIZED = { error: "unauthorized" as const, message: "Sign in again" };

export const account = new OpenAPIHono<{ Bindings: CloudflareBindings; Variables: SessionVariables }>({
  // No request part can fail validation (every header is optional text), so this is only a safety net.
  defaultHook: (result, c) => {
    if (!result.success) return c.json(INTERNAL_ERROR, 500);
  },
});

account.onError((error, c) => {
  // Never Hono's default handler, which prints the error (a D1 error carries the bound values).
  if (error instanceof HTTPException && error.status === 429) return c.json(RATE_LIMITED, 429);
  console.error("account-delete: unexpected error");
  return c.json(INTERNAL_ERROR, 500);
});

const header = (value: string | undefined) => (typeof value === "string" ? value.trim() : "");

account.openapi(deleteAccount, async (c) => {
  c.header("cache-control", "no-store");
  const userId = c.get("userId");
  const secret = c.env.BETTER_AUTH_SECRET;
  if (typeof userId !== "string" || userId.length === 0) return c.json(UNAUTHORIZED, 401);
  // requireSession has already refused without the secret; this is for the type checker.
  if (typeof secret !== "string") return c.json(DELETION_UNAVAILABLE, 503);

  const code = header(c.req.header("x-apple-authorization-code"));
  const usableCode = code.length > 0 && code.length <= MAX_CODE_LENGTH && CODE_PATTERN.test(code) ? code : null;
  const device = header(c.req.header("x-device-token")).toLowerCase();
  const deviceToken = isDeviceToken(device) ? device : null;
  const google = header(c.req.header("x-google-token"));
  const googleToken = google.length >= MIN_GOOGLE_TOKEN_LENGTH && google.length <= MAX_GOOGLE_TOKEN_LENGTH && GOOGLE_TOKEN_PATTERN.test(google) ? google : null;

  const db = c.env.DB;
  const now = Date.now();
  let sub: string | null;
  let subscriptions: { id: string; state: string }[];
  let channels: { id: string; resourceId: string }[] = [];
  try {
    // What the steps after the batch need, read by the session's user ID.
    const [accountRows, entitlementRows] = await db.batch([
      db.prepare("SELECT account_id AS sub FROM account WHERE user_id = ?1 AND provider_id = 'apple' LIMIT 1").bind(userId),
      db.prepare("SELECT original_transaction_id AS id, state FROM entitlements WHERE user_id = ?1").bind(userId),
    ]);
    sub = ((accountRows!.results as { sub: string }[])[0]?.sub ?? null) || null;
    subscriptions = entitlementRows!.results as { id: string; state: string }[];

    const statements: D1PreparedStatement[] = await markStatements(
      db,
      secret,
      userId,
      subscriptions.map((row) => row.id),
      now,
    );
    const channelIndex = statements.length;
    if (deviceToken) {
      statements.push(db.prepare("SELECT id, resource_id AS resourceId FROM calendar_channels WHERE device_token = ?1").bind(deviceToken));
      statements.push(db.prepare("DELETE FROM calendar_channels WHERE device_token = ?1").bind(deviceToken));
    }
    statements.push(db.prepare("DELETE FROM user WHERE id = ?1").bind(userId));
    for (const table of USER_TABLES) statements.push(db.prepare(`DELETE FROM ${table} WHERE user_id = ?1`).bind(userId));
    const results = await db.batch(statements);
    if (deviceToken) channels = results[channelIndex]!.results as { id: string; resourceId: string }[];
  } catch {
    console.error("account-delete: database failed; deletion not confirmed");
    return c.json(DELETION_UNAVAILABLE, 503);
  }

  // The account is gone. What follows is best effort and never changes that.
  const config = signInWithAppleConfig(c.env);
  if (usableCode && !config) console.error("account-delete: Sign in with Apple secrets are not set; access not revoked");
  if (usableCode && config && !sub) console.warn("account-delete: no Apple account row; access not revoked");
  const revoke: Promise<RevokeOutcome | null> = usableCode && config && sub ? revokeAppleAccess(config, usableCode, sub, now) : Promise.resolve(null);
  const stop: Promise<unknown> = googleToken && channels.length > 0 ? stopChannels(channels, googleToken) : Promise.resolve();
  const after = Promise.all([revoke, stop]).then(([outcome]) => outcome);
  try {
    c.executionCtx.waitUntil(after);
  } catch {
    // No execution context (the tests' app.request without one): awaiting below is all there is.
  }
  const outcome = await after;

  return c.json(
    {
      deleted: true,
      appleAccessRevoked: outcome === "revoked",
      subscriptionMayRenew: subscriptions.some((row) => !CLOSED_STATES.has(row.state)),
    },
    200,
  );
});
