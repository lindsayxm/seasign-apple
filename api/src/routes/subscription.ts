import { OpenAPIHono, createRoute, z } from "@hono/zod-openapi";
import { drizzle } from "drizzle-orm/d1";
import { HTTPException } from "hono/http-exception";
import { APPLE_CHECK_LIMITS, userLimitKey, withinAppleLimit } from "../lib/apple-recheck.ts";
import { TRANSACTION_ID_PATTERN, appStoreConfig, getAllSubscriptionStatuses, type AppleSubscription } from "../lib/appstore.ts";
import {
  APPLE_ENVIRONMENTS,
  ENTITLEMENT_STATES,
  isActive,
  linkedSubscription,
  recordVerifiedSubscription,
  tierOf,
  type RecordOutcome,
} from "../lib/entitlements.ts";
import { RATE_LIMITED, retryAfterHeader } from "../lib/rate-limit.ts";
import { requireSession, type SessionVariables } from "../lib/session.ts";
import { isJsonContentType } from "../lib/site-reader.ts";

// Linking an App Store subscription to the signed-in account (task 227; plan
// plans/2026-11-27-two-tiers-and-own-ai-key.md, "How the server checks a
// subscription"; decisions in memory/decisions/2026-11-27-user-decisions.md).
//
// The phone sends the transaction ID of its current subscription transaction
// and the purchase token (the appAccountToken UUID it passed at purchase).
// The Worker asks Apple (src/lib/appstore.ts) and takes the bundle ID,
// product, environment, status, expiry, revocation and token from Apple's
// answer, never from the phone. It links only the one subscription in that
// answer whose token equals the phone's, whose bundle ID is ours, whose
// product is one of the two, and which Apple does not mark as upgraded. A
// transaction with no token is refused. A sandbox subscription counts the
// same as a real one; the row keeps its environment. A subscription already
// linked to another account answers 409 and is never moved.
//
// THE HARD RULE (memory/decisions/2026-11-24-subscription-gate-and-ai-lapse-
// rule.md): this route grants nothing by itself. It records what Apple says,
// including a state that is not active; the gates read the record. Anything
// that cannot be checked (Apple unreachable, an answer that cannot be read,
// missing secrets, a D1 error) is 503 with nothing written.
//
// Every refusal of a subscription (no such transaction in either
// environment, no token, a token that differs, another app's bundle ID, an
// unknown product) is the same fixed 422, so the route does not tell a caller
// which transaction IDs exist or what they carry. Log lines are fixed text:
// never the token, the transaction ID, the user ID or the key. Answers are
// no-store and the route is rate limited (both in app.ts).

const UUID_PATTERN = /^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$/;

const SubscriptionLinkRequestSchema = z
  .strictObject({
    transactionId: z.string().regex(TRANSACTION_ID_PATTERN).openapi({
      description: "The ID of the phone's current verified subscription transaction (StoreKit `Transaction.id`, or its `originalID`): 1 to 32 decimal digits",
      example: "2000000123456789",
    }),
    appAccountToken: z.string().regex(UUID_PATTERN).openapi({
      description:
        "The purchase token: the UUID the app passed as the purchase's appAccountToken, read back from the same transaction. Compared with Apple's copy without regard to case",
      example: "7d3c1f0a-2b4e-4c6d-8e9f-0a1b2c3d4e5f",
    }),
  })
  .openapi("SubscriptionLinkRequest");

const SubscriptionLinkSchema = z
  .object({
    linked: z.boolean().openapi({ description: "Always true: the subscription belongs to this account" }),
    active: z.boolean().openapi({
      description:
        "Whether this subscription is active now by the server's rule: Apple's status is active, it is not revoked and it has not expired. Grace period and billing retry are not active",
    }),
    tier: z.enum(["base", "ai"]).openapi({ description: "The tier of the subscription's current product: base (no AI search) or ai. AI search needs active and ai" }),
    state: z.enum(ENTITLEMENT_STATES).openapi({ description: "Apple's status in the server's words: active, expired, billing_retry, grace_period or revoked" }),
    expiresAt: z.number().int().nullable().openapi({ description: "When the current period ends, Unix milliseconds, as Apple gives it; null when Apple gave none", example: 1767225600000 }),
    environment: z.enum(APPLE_ENVIRONMENTS).openapi({ description: "Apple's environment of the subscription: Production, or Sandbox (TestFlight, App Review, sandbox testers), which counts the same" }),
  })
  .openapi("SubscriptionLink", { description: "The subscription as the server has recorded it for this account, after asking Apple" });

const ERROR_CODES = ["invalid_request", "unauthorized", "already_linked", "not_linkable", "rate_limited", "internal_error", "auth_unavailable", "verification_unavailable"] as const;

const SubscriptionErrorSchema = z
  .object({
    error: z.enum(ERROR_CODES).openapi({ description: "Machine-readable reason" }),
    message: z.string().openapi({ description: "Fixed human-readable text for the code" }),
  })
  .openapi("SubscriptionError");

const errorResponse = (description: string) => ({ description, content: { "application/json": { schema: SubscriptionErrorSchema } } });

const postSubscriptionLink = createRoute({
  method: "post",
  path: "/v1/subscription/link",
  operationId: "postSubscriptionLink",
  summary: "Link the phone's App Store subscription to the signed-in account, after asking Apple for its state",
  description:
    "Needs a session: `Authorization: Bearer <token>` from sign-in. The server asks Apple (production first, then the sandbox) and records Apple's answer. Safe to call again: a repeat brings the record up to date with Apple (a renewal, an upgrade, a lapse). Grants nothing by itself; paid routes check the record",
  security: [{ bearerAuth: [] }],
  middleware: [requireSession] as const,
  request: {
    body: { required: true, content: { "application/json": { schema: SubscriptionLinkRequestSchema } } },
  },
  responses: {
    200: { description: "Linked (or already linked to this account), with the state Apple gave", content: { "application/json": { schema: SubscriptionLinkSchema } } },
    400: errorResponse("invalid_request: a body that is not JSON or not sent as application/json, a field of the wrong shape, or a field not listed"),
    401: errorResponse("unauthorized: no session, or one that has ended; sign in again"),
    409: errorResponse("already_linked: this App Store subscription belongs to another account. It is never moved; nothing changed"),
    422: errorResponse(
      "not_linkable: Apple knows no such transaction in either environment, or the subscription has no purchase token or a different one, belongs to another app, or is not one of this app's two products. Nothing was written",
    ),
    429: { ...errorResponse("rate_limited: too many requests from this network, or from this account"), headers: retryAfterHeader(true) },
    500: errorResponse("internal_error: something went wrong in the API"),
    503: errorResponse(
      "auth_unavailable: accounts are not set up on this server, or the session could not be checked; try again. verification_unavailable: the subscription could not be checked with Apple now (Apple unreachable or failing, the server's App Store keys missing, or a storage error); nothing was written. Try again later; do not treat this as a lapse",
    ),
  },
});

const INVALID_REQUEST = {
  error: "invalid_request" as const,
  message: "Send a JSON body with transactionId (1 to 32 digits) and appAccountToken (a UUID)",
};
const ALREADY_LINKED = { error: "already_linked" as const, message: "This subscription belongs to another account" };
const NOT_LINKABLE = { error: "not_linkable" as const, message: "This purchase could not be linked to your account" };
const VERIFICATION_UNAVAILABLE = { error: "verification_unavailable" as const, message: "The subscription could not be checked with the App Store. Try again later" };
const INTERNAL_ERROR = { error: "internal_error" as const, message: "Something went wrong" };
const UNAUTHORIZED = { error: "unauthorized" as const, message: "Sign in again" };

export const subscription = new OpenAPIHono<{ Bindings: CloudflareBindings; Variables: SessionVariables }>({
  defaultHook: (result, c) => {
    if (!result.success) return c.json(INVALID_REQUEST, 400);
  },
});

subscription.openAPIRegistry.registerComponent("securitySchemes", "bearerAuth", {
  type: "http",
  scheme: "bearer",
  description: "The session token from sign-in (the `set-auth-token` header of POST /api/auth/sign-in/social)",
});

subscription.onError((error, c) => {
  if (error instanceof HTTPException && (error.status === 400 || error.status === 415)) return c.json(INVALID_REQUEST, 400);
  console.error("subscription-link: unexpected error");
  return c.json(INTERNAL_ERROR, 500);
});

/** Why nothing in Apple's answer can be linked, as a fixed word for the log line. */
function refusalReason(subscriptions: AppleSubscription[], bundleOk: boolean, bundleId: string): string {
  if (subscriptions.length === 0) return "no subscriptions";
  if (!bundleOk || subscriptions.every((s) => s.bundleId !== bundleId)) return "bundle";
  if (subscriptions.every((s) => s.appAccountToken === null)) return "no token";
  if (subscriptions.every((s) => tierOf(s.productId) === null)) return "product";
  return "token or upgraded";
}

subscription.openapi(postSubscriptionLink, async (c) => {
  if (!isJsonContentType(c.req.header("content-type"))) return c.json(INVALID_REQUEST, 400);
  const request = c.req.valid("json") as z.infer<typeof SubscriptionLinkRequestSchema> | undefined;
  if (!request || typeof request.transactionId !== "string" || typeof request.appAccountToken !== "string") return c.json(INVALID_REQUEST, 400);
  const userId = c.get("userId");
  if (typeof userId !== "string" || userId.length === 0) return c.json(UNAUTHORIZED, 401);

  const config = appStoreConfig(c.env);
  if (!config) {
    console.error("subscription-link: App Store Server API secrets are not set");
    return c.json(VERIFICATION_UNAVAILABLE, 503);
  }

  // Per account as well as per address (task 228, from task 227's review):
  // many addresses under free accounts cannot spend the key's quota at Apple.
  if (!(await withinAppleLimit(c.env, APPLE_CHECK_LIMITS.perUser, userLimitKey(userId)))) {
    c.header("Retry-After", String(APPLE_CHECK_LIMITS.perUser.period));
    return c.json(RATE_LIMITED, 429);
  }

  const lookup = await getAllSubscriptionStatuses(config, request.transactionId);
  if (lookup.outcome === "unavailable") return c.json(VERIFICATION_UNAVAILABLE, 503);
  if (lookup.outcome === "not_found") {
    console.warn("subscription-link: refused: transaction not found");
    return c.json(NOT_LINKABLE, 422);
  }

  const token = request.appAccountToken.toLowerCase();
  const bundleOk = lookup.bundleId === config.bundleId;
  const candidates = lookup.subscriptions.filter(
    (s) => bundleOk && s.bundleId === config.bundleId && tierOf(s.productId) !== null && !s.isUpgraded && s.appAccountToken !== null && s.appAccountToken.toLowerCase() === token,
  );
  if (candidates.length !== 1) {
    // More than one subscription carrying one purchase token is not a shape
    // the app makes (a new token per purchase, one subscription group); it is
    // refused rather than guessed at.
    console.warn(`subscription-link: refused: ${candidates.length > 1 ? "token on several subscriptions" : refusalReason(lookup.subscriptions, bundleOk, config.bundleId)}`);
    return c.json(NOT_LINKABLE, 422);
  }
  const found = candidates[0]!;

  const db = drizzle(c.env.DB);
  const now = Date.now();
  let recorded: RecordOutcome;
  try {
    recorded = await recordVerifiedSubscription(
      db,
      userId,
      {
        originalTransactionId: found.originalTransactionId,
        productId: found.productId,
        environment: found.environment,
        state: found.state,
        expiresAt: found.expiresAt,
        revokedAt: found.revokedAt,
        signedAt: found.signedAt,
        transactionSignedAt: found.transactionSignedAt,
      },
      now,
    );
  } catch {
    console.error("subscription-link: storing failed");
    return c.json(VERIFICATION_UNAVAILABLE, 503);
  }
  if (recorded.outcome === "other_account") {
    console.warn("subscription-link: refused: linked to another account");
    return c.json(ALREADY_LINKED, 409);
  }
  if (recorded.outcome === "invalid") {
    // Apple's facts did not pass the record's checks (a time out of range, a
    // signedDate far ahead of this server's clock): nothing written.
    console.error("subscription-link: Apple's facts were refused by the record");
    return c.json(VERIFICATION_UNAVAILABLE, 503);
  }

  // Answer from what is stored now, so a stale answer is never reported as Apple's.
  let row;
  try {
    row = await linkedSubscription(db, userId, found.originalTransactionId);
  } catch {
    console.error("subscription-link: reading back failed");
    return c.json(VERIFICATION_UNAVAILABLE, 503);
  }
  const tier = row ? tierOf(row.productId) : null;
  const state = row && (ENTITLEMENT_STATES as readonly string[]).includes(row.state) ? (row.state as (typeof ENTITLEMENT_STATES)[number]) : null;
  const environment = row && (APPLE_ENVIRONMENTS as readonly string[]).includes(row.environment) ? (row.environment as (typeof APPLE_ENVIRONMENTS)[number]) : null;
  if (!row || !tier || !state || !environment) {
    console.error("subscription-link: stored row unreadable");
    return c.json(VERIFICATION_UNAVAILABLE, 503);
  }
  return c.json({ linked: true, active: isActive(row, now), tier, state, expiresAt: row.expiresAt, environment }, 200);
});
