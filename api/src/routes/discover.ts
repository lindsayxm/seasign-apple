import { OpenAPIHono, createRoute, z } from "@hono/zod-openapi";
import { drizzle, type DrizzleD1Database } from "drizzle-orm/d1";
import { HTTPException } from "hono/http-exception";
import { aiSearchAllowed } from "../lib/ai-gate.ts";
import { carriedUseToday } from "../lib/ai-use-marks.ts";
import { keepDailySearch, reserveDailySearch, secondsToNextUtcDay, type KeptSearch } from "../lib/ai-searches.ts";
import { isTimeZone } from "../lib/calendar.ts";
import { requireSession, type SessionVariables } from "../lib/session.ts";
import { isJsonContentType } from "../lib/site-reader.ts";
import { retryAfterHeader } from "../lib/rate-limit.ts";
import { collapseSpace } from "../lib/text.ts";
import { anthropic } from "../llm/anthropic.ts";
import { callProvider } from "../llm/http.ts";
import { finalItems, holdsKeyRun, keyRuns } from "../llm/results.ts";
import { DiscoverFailure, type DiscoverErrorCode, type SearchQuery } from "../llm/types.ts";

// AI search on Seasign's own Claude API key (task 224; plan
// plans/2026-11-27-two-tiers-and-own-ai-key.md). It spends the project's
// money, so THE HARD RULE (memory/decisions/2026-11-24-subscription-gate-and-
// ai-lapse-rule.md) is enforced here, and every refusal comes before the
// day's reservation and before any call to Anthropic:
//
//   1. the per-address limit and the body cap (app.ts);
//   2. a session (requireSession): 401, or 503 when it cannot be read;
//   3. the body (400), so a bad request costs no call to Apple;
//   4. the key, the Worker secret ANTHROPIC_API_KEY: missing or malformed 503;
//   5. the AI gate (src/lib/ai-gate.ts): active, AI tier, confirmed with
//      Apple within the hour (re-asked when not): 403 or 503;
//   6. the day's reservation, one D1 statement (src/lib/ai-searches.ts):
//      a kept result is answered with no call, a used day is 429;
//   7. the one call to Anthropic; then the result is kept. Both run under
//      ctx.waitUntil, so a client that disconnects does not cancel them.
//      Whatever Anthropic answers, the day stays used: nothing gives it
//      back (task 243, the user's decision of 2026-11-30), so one account
//      causes at most one call to Anthropic a UTC day.
//
// The key is used only in Anthropic's auth header. It is never logged,
// stored, cached or echoed: every error answer is one of the fixed bodies
// below, log lines carry only a code, and an item holding any 8 consecutive
// characters of it is not returned. The kept result holds the person's
// interests: it is keyed by the session's user ID only and never logged.

const MAX_INTERESTS = 20;
const MAX_INTEREST_CHARS = 80;
/** Bounds on the key secret. Anthropic's keys are about 100 characters. */
export const MIN_KEY_LENGTH = 16;
export const MAX_KEY_LENGTH = 512;
/** Printable ASCII without spaces: how Anthropic's keys are written. */
const KEY_PATTERN = /^[\x21-\x7e]+$/;

/** The key from the Worker secret, or null when it is not set or not shaped like a key. Never logged. */
export function anthropicKey(env: Partial<CloudflareBindings>): string | null {
  const key = env.ANTHROPIC_API_KEY;
  if (typeof key !== "string") return null;
  const trimmed = key.trim();
  return trimmed.length >= MIN_KEY_LENGTH && trimmed.length <= MAX_KEY_LENGTH && KEY_PATTERN.test(trimmed) ? trimmed : null;
}

/**
 * `timezone` is an IANA zone name: `UTC`, or a name in one of the database's
 * geographic areas (`America/Chicago`, `America/Argentina/Buenos_Aires`).
 * Offsets (`+05:00`), abbreviations (`CST`), `Etc/GMT+5` and lower-case
 * spellings are refused by this shape before `isTimeZone` is asked, whatever
 * the runtime's Intl would accept. The app's rule (`SearchDay.ianaName`) sends
 * nothing outside it.
 */
const IANA_ZONE = /^(?:UTC|(?:Africa|America|Antarctica|Arctic|Asia|Atlantic|Australia|Europe|Indian|Pacific)(?:\/[A-Z][A-Za-z0-9_+-]*){1,2})$/;
export const isIanaZone = (name: string) => IANA_ZONE.test(name) && isTimeZone(name);

/** An interest as it is used: white space collapsed, controls removed; null when it is empty or too long. */
function cleanInterest(text: string): string | null {
  const clean = collapseSpace(text);
  const length = [...clean].length;
  return length >= 1 && length <= MAX_INTEREST_CHARS ? clean : null;
}

const DiscoverRequestSchema = z
  .object({
    interests: z
      .array(z.string().max(400).refine((text) => cleanInterest(text) !== null))
      .min(1)
      .max(MAX_INTERESTS)
      .openapi({
        description: "Topics to find recent publications on: 1 to 20, each 1 to 80 characters after trimming",
        example: ["tide pools", "new telescopes"],
      }),
    timezone: z
      .string()
      .refine(isIanaZone)
      .optional()
      .openapi({
        description:
          "IANA time zone name of the device (`UTC`, or Area/Location such as America/Chicago); sets what \"today\" is in the search. Offsets such as +05:00 and abbreviations such as CST are refused. Defaults to UTC. The daily limit counts UTC days whatever this says",
        example: "America/Chicago",
      }),
  })
  .openapi("DiscoverRequest");

const DiscoverItemSchema = z
  .object({
    title: z.string().openapi({ description: "Headline as plain text, at most 300 characters", example: "A new telescope sees first light" }),
    link: z.string().openapi({
      description: "The page's address as the web search returned it: an absolute https URL",
      example: "https://news.example.com/science/new-telescope-first-light/",
    }),
    source: z.string().openapi({ description: "Publication or site name, at most 120 characters; the host name when none is given", example: "Example News" }),
    published: z.string().nullable().openapi({
      format: "date-time",
      description: "When it was published, as a UTC instant at second precision; null when unknown. Never in the future",
      example: "2026-11-14T00:00:00Z",
    }),
    excerpt: z.string().nullable().openapi({
      description: "One sentence on what it is about, written by the model, at most 300 characters; null when it gave none",
      example: "The observatory released its first images on Friday.",
    }),
    interest: z.string().nullable().openapi({ description: "Which of the request's interests it matched, as sent; null when unclear", example: "new telescopes" }),
  })
  .openapi("DiscoverItem");

const DiscoverSchema = z
  .object({
    items: z.array(DiscoverItemSchema).openapi({
      description:
        "Recent publications found by Claude's web search, at most 20, each link once. Only pages the search results or citations include are returned; may be empty",
    }),
    searchedAt: z.string().openapi({ format: "date-time", description: "When the search was answered, UTC, second precision", example: "2026-11-15T14:00:00Z" }),
    kept: z.boolean().openapi({
      description:
        "True when this is the account's search of the day answered again: one search per account per UTC day, and later requests the same day get its result with no new search. False for a new search",
    }),
  })
  .openapi("Discover");

const ERROR_CODES = [
  "invalid_request",
  "unauthorized",
  "subscription_required",
  "ai_plan_required",
  "rate_limited",
  "daily_limit_reached",
  "internal_error",
  "provider_error",
  "auth_unavailable",
  "entitlement_unavailable",
  "search_unavailable",
  "timeout",
] as const;

const DiscoverErrorSchema = z
  .object({
    error: z.enum(ERROR_CODES).openapi({ description: "Machine-readable reason" }),
    message: z.string().openapi({ description: "Fixed human-readable text for the code; never Anthropic's own words" }),
  })
  .openapi("DiscoverError");

const errorResponse = (description: string) => ({ description, content: { "application/json": { schema: DiscoverErrorSchema } } });

const postDiscover = createRoute({
  method: "post",
  path: "/v1/discover",
  operationId: "postDiscover",
  summary: "Recent publications on the user's interests, found by Claude with web search (AI plan only, one search a day)",
  description:
    "Needs a session (`Authorization: Bearer <token>` from sign-in) and an active subscription of the AI plan, which the server checks with Apple at least hourly. One search per account per UTC day: a later request the same day answers that search's result again, marked `kept`, whatever interests it sends",
  security: [{ bearerAuth: [] }],
  middleware: [requireSession] as const,
  request: {
    body: { required: true, content: { "application/json": { schema: DiscoverRequestSchema } } },
  },
  responses: {
    200: { description: "What the search found, new or kept from earlier today", content: { "application/json": { schema: DiscoverSchema } } },
    400: errorResponse(
      "invalid_request: a body that is not JSON or not sent as application/json, no interests or more than 20, an interest empty or over 80 characters, or a time zone that is not a known IANA name",
    ),
    401: errorResponse("unauthorized: no session, or one that has ended; sign in again"),
    403: errorResponse(
      "subscription_required: the account has no active subscription (expired, billing retry, grace period, revoked, or none). ai_plan_required: the subscription is active but is the plan without AI search",
    ),
    429: {
      ...errorResponse(
        "rate_limited: too many requests from this network (Retry-After gives the seconds to wait). daily_limit_reached: this account's search of the day has already been used (it is still running, or it failed) and there is no result kept to answer with (Retry-After gives the seconds to the next UTC day)",
      ),
      headers: retryAfterHeader(true),
    },
    500: errorResponse("internal_error: something went wrong in the API; once the search had started, it counts as the day's search"),
    502: errorResponse(
      "provider_error: the search could not be completed (Anthropic failed, refused or answered in a way that could not be read); it counts as the day's search, so the next one is on the next UTC day",
    ),
    503: errorResponse(
      "auth_unavailable: accounts are not set up on this server, or the session could not be read. entitlement_unavailable: the subscription could not be checked (Apple unreachable or not confirming it, the server's App Store keys missing, or a storage error); not a lapse. search_unavailable: AI search is not set up on this server, or the day's search could not be recorded. Nothing was sent to Anthropic. Try again later",
    ),
    504: errorResponse("timeout: the search took more than 25 seconds; it counts as the day's search"),
  },
});

const INVALID_REQUEST = {
  error: "invalid_request" as const,
  message: "Send a JSON body with 1 to 20 interests of 1 to 80 characters",
};

const INTERNAL_ERROR = { error: "internal_error" as const, message: "Something went wrong" };
const UNAUTHORIZED = { error: "unauthorized" as const, message: "Sign in again" };
const SEARCH_UNAVAILABLE = { error: "search_unavailable" as const, message: "AI search is not available right now. Try again later" };
const DAILY_LIMIT = { error: "daily_limit_reached" as const, message: "Today's AI search has already been used. Try again tomorrow" };
const PROVIDER_ERROR = { error: "provider_error" as const, message: "The search could not be completed. It counts as today's search; try again tomorrow" };
const TIMEOUT = { error: "timeout" as const, message: "The search took too long" };

export const discover = new OpenAPIHono<{ Bindings: CloudflareBindings; Variables: SessionVariables }>({
  // A fixed message: the validator's report could quote the body.
  defaultHook: (result, c) => {
    if (!result.success) return c.json(INVALID_REQUEST, 400, { "cache-control": "no-store" });
  },
});

// JSON that does not parse and a body that is not application/json are
// answered like a bad body. Anything else is a bug: reported without its text.
discover.onError((error, c) => {
  if (error instanceof HTTPException && (error.status === 400 || error.status === 415)) return c.json(INVALID_REQUEST, 400, { "cache-control": "no-store" });
  console.error("discover: unexpected error");
  return c.json(INTERNAL_ERROR, 500, { "cache-control": "no-store" });
});

/** Today's date in the zone, YYYY-MM-DD. */
const dateIn = (now: number, timeZone: string) =>
  new Intl.DateTimeFormat("en-CA", { timeZone, year: "numeric", month: "2-digit", day: "2-digit" }).format(new Date(now));

const instantOf = (ms: number) => new Date(Math.floor(ms / 1000) * 1000).toISOString().replace(/\.\d{3}Z$/, "Z");

discover.openapi(postDiscover, async (c) => {
  // Every answer of this route is about one account: never cached.
  c.header("cache-control", "no-store");
  if (!isJsonContentType(c.req.header("content-type"))) return c.json(INVALID_REQUEST, 400);
  const body = c.req.valid("json") as Partial<z.infer<typeof DiscoverRequestSchema>> | undefined;
  if (!body || !Array.isArray(body.interests)) return c.json(INVALID_REQUEST, 400);
  const userId = c.get("userId");
  if (typeof userId !== "string" || userId.length === 0) return c.json(UNAUTHORIZED, 401);

  // Cleaned, and each one once whatever its case.
  const interests: string[] = [];
  for (const raw of body.interests) {
    const interest = cleanInterest(raw);
    if (interest === null) return c.json(INVALID_REQUEST, 400);
    if (!interests.some((known) => known.toLowerCase() === interest.toLowerCase())) interests.push(interest);
  }

  const key = anthropicKey(c.env);
  if (!key) {
    console.error("discover: ANTHROPIC_API_KEY is not set");
    return c.json(SEARCH_UNAVAILABLE, 503);
  }

  // One clock reading for the gate, the day of the limit and the search.
  const now = Date.now();
  const query = { interests, today: dateIn(now, body.timezone ?? "UTC"), timezone: body.timezone };

  const gate = await aiSearchAllowed(c.env, userId, now);
  if (!gate.allowed) return c.json(gate.refusal.body, gate.refusal.status);

  // A subscription whose search of today was used by an account since
  // deleted keeps today used (task 223, src/lib/ai-use-marks.ts). A read
  // error refuses, never lets the search through.
  const carried = await carriedUseToday(c.env.DB, c.env.BETTER_AUTH_SECRET ?? "", userId, now);
  if (carried === "unavailable") return c.json(SEARCH_UNAVAILABLE, 503);
  if (carried === "carried") {
    c.header("Retry-After", String(secondsToNextUtcDay(now)));
    return c.json(DAILY_LIMIT, 429);
  }

  const db = drizzle(c.env.DB);
  const reservation = await reserveDailySearch(db, userId, now);
  if (reservation.outcome === "unavailable") return c.json(SEARCH_UNAVAILABLE, 503);
  if (reservation.outcome === "kept") return c.json({ ...reservation.kept, kept: true }, 200);
  if (reservation.outcome === "used") {
    c.header("Retry-After", String(secondsToNextUtcDay(now)));
    return c.json(DAILY_LIMIT, 429);
  }

  // The day is used from here on, whatever happens next. The call and the
  // keep run as one task handed to ctx.waitUntil: a client that disconnects
  // mid-search cancels the handler, but not this task (Workers docs, Limits >
  // Duration: waitUntil extends execution up to 30 s after a disconnect,
  // beyond the 25 s deadline of the call), so a search that succeeds is kept
  // and answered `kept` to the next request. The handler awaits the same
  // task to answer.
  const search = runSearch({ db, userId, now, key, query, interests });
  try {
    c.executionCtx.waitUntil(search);
  } catch {
    // No execution context (the tests' app.request without one): awaiting below is all there is.
  }
  const outcome = await search;
  if (outcome.kind === "found") return c.json({ ...outcome.result, kept: false }, 200);
  if (outcome.kind === "bug") return c.json(INTERNAL_ERROR, 500);
  return outcome.code === "timeout" ? c.json(TIMEOUT, 504) : c.json(PROVIDER_ERROR, 502);
});

type SearchOutcome = { kind: "found"; result: KeptSearch } | { kind: "failed"; code: DiscoverErrorCode } | { kind: "bug" };

/**
 * The one call to Anthropic for a reservation this request holds, then the
 * keep. A failure leaves the reservation as it is, so the day stays used.
 * Never throws, so the task handed to waitUntil always settles. Log lines
 * are fixed text and a code.
 */
async function runSearch(job: {
  db: DrizzleD1Database;
  userId: string;
  now: number;
  key: string;
  query: SearchQuery;
  interests: string[];
}): Promise<SearchOutcome> {
  const { db, userId, now, key, query, interests } = job;
  let output;
  try {
    output = await callProvider(anthropic, key, query);
  } catch (error) {
    if (!(error instanceof DiscoverFailure)) {
      // Every Anthropic and network failure is a DiscoverFailure by now, so
      // this is a bug here. The day stays used, as after any failure.
      console.error("discover: anthropic unexpected failure");
      return { kind: "bug" };
    }
    // The day stays used (no give-back since task 243).
    const code: DiscoverErrorCode = error.code;
    console.warn(`discover: anthropic failed: ${code}`);
    return { kind: "failed", code };
  }

  try {
    const finishedAt = Date.now();
    // Anthropic or a page could put the key, or part of it, into the model's
    // text; an item holding any 8 consecutive characters of it is not
    // returned (nor kept).
    const runs = keyRuns(key);
    const items = finalItems(output, interests, Math.floor(finishedAt / 1000)).filter(
      (item) => !Object.values(item).some((value) => typeof value === "string" && holdsKeyRun(value, runs)),
    );
    const result = { items, searchedAt: instantOf(finishedAt) };
    // A result that could not be kept leaves the day used with nothing to answer later (logged there).
    await keepDailySearch(db, userId, now, result);
    return { kind: "found", result };
  } catch {
    console.error("discover: reading the answer failed unexpectedly");
    return { kind: "bug" };
  }
}
