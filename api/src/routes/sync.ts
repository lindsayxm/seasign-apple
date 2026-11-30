import { OpenAPIHono, createRoute, z } from "@hono/zod-openapi";
import type { Context } from "hono";
import { HTTPException } from "hono/http-exception";
import { requireEntitlement } from "../lib/entitlements.ts";
import { retryAfterHeader } from "../lib/rate-limit.ts";
import { recheckLapsedRenewal } from "../lib/renewal-recheck.ts";
import { requireSession, type SessionVariables } from "../lib/session.ts";
import { isJsonContentType } from "../lib/site-reader.ts";
import { SyncCryptoError, calendarLinkKey, decryptCalendarLink, decryptSyncSetting, encryptCalendarLink, encryptSyncSetting, syncEncryptionKey } from "../lib/sync-crypto.ts";
import { STARTER_UPDATED_AT, UUID_PATTERN, uuidV5 } from "../lib/sync-ids.ts";
import {
  DEFAULT_PULL_ROWS,
  MAX_PULL_PAGE_BYTES,
  MAX_PULL_ROWS,
  MAX_PUSH_ROWS,
  SYNCED_SETTING_KEYS,
  SYNC_TABLES,
  formatCursor,
  heldToServerClock,
  parseCursor,
  pullRows,
  pullSettings,
  pushRows,
  pushSettings,
  type PushRow,
  type SettingWrite,
  type StoredRow,
  type SyncTableName,
  type SyncedSettingKey,
} from "../lib/sync-store.ts";

// Sync between a subscriber's phones (task 222; plan plans/2026-11-24-
// account-and-subscription.md phase B3). One pull and one push route per
// collection, plus settings:
//
//   GET/POST /v1/sync/settings
//   GET/POST /v1/sync/calendar-links
//   GET/POST /v1/sync/sites
//   GET/POST /v1/sync/saved-items
//   GET/POST /v1/sync/list-items
//
// Every route: a session (requireSession, 401), a quick re-check with Apple
// when a row looks lapsed (src/lib/renewal-recheck.ts), then an active
// subscription of either tier (requireEntitlement: 403 subscription_required,
// 503 entitlement_unavailable). Sync needs no AI tier. On a lapse sync pauses
// and the server keeps the rows. Every D1 statement is scoped by the session's
// user ID (src/lib/sync-store.ts), never by anything in the request. Answers
// are no-store and the routes are rate limited per address (app.ts).
//
// Calendar links are credentials: encrypted at rest (src/lib/sync-crypto.ts),
// never logged, never in an error answer (every error body is fixed). The
// calendar-link routes answer 503 sync_unavailable without the key.
//
// The AI mode and the interests sync as the settings `aiMode` and
// `aiInterests` (task 244; the user's decision of 2026-11-30). They are data
// only: nothing in the API reads them, and no sync route starts or permits an
// AI search; POST /v1/discover keeps its own checks (THE HARD RULE: no AI on a
// lapsed subscription) and takes its interests from its own request body. The
// interests are the person's own words: encrypted at rest with the calendar
// links' key (src/lib/sync-crypto.ts, their own additional data), never
// logged, never quoted in an error. Without the key, a settings push that
// carries them, or a settings pull while they are stored, is 503
// sync_unavailable; the other settings still sync otherwise.
//
// NOT SYNCED, on purpose:
// - Google Calendar: the refresh token stays in the phone's Keychain, the
//   connection state and the chosen calendars stay on the phone (each phone
//   connects itself; a token on the server would be a credential to Google).
// - `aiSharingConfirmed`, the person's confirmation on a phone that AI search
//   sends their interests to Anthropic: asked on each phone.
// - The settings `voiceIdentifier` (voices are installed per phone),
//   `aiLastSentAt`, `aiKeyRefused`, `aiLastProblemRaw` (this phone's own
//   search state), and `aiProviderRaw` and `aiDailyCap` (gone with AI search
//   on Seasign's key, plans/2026-11-27-two-tiers-and-own-ai-key.md). A saved
//   item's `providerRaw` likewise.
// - The day's AI search count (`SearchCount`; the server counts AI searches).
// - Everything in the phone's cache store (sky, events, feed items, Google
//   events, watch records): fetched again from the API.
// - The subscription itself: Apple's, linked by POST /v1/subscription/link.

const MIN_TIME = STARTER_UPDATED_AT;
const MAX_TIME = 1e13 - 1;

// ───────────────────────── fixed answers ─────────────────────────

const INVALID_REQUEST = { error: "invalid_request" as const, message: "The sync request is not in the expected form" };
const INTERNAL_ERROR = { error: "internal_error" as const, message: "Something went wrong" };
const UNAUTHORIZED = { error: "unauthorized" as const, message: "Sign in again" };
const SYNC_UNAVAILABLE = { error: "sync_unavailable" as const, message: "Sync is not available right now. Try again later" };
const NO_STORE = { "cache-control": "no-store" };

const ERROR_CODES = [
  "invalid_request",
  "unauthorized",
  "subscription_required",
  "rate_limited",
  "internal_error",
  "auth_unavailable",
  "entitlement_unavailable",
  "sync_unavailable",
] as const;

const SyncErrorSchema = z
  .object({
    error: z.enum(ERROR_CODES).openapi({ description: "Machine-readable reason" }),
    message: z.string().openapi({ description: "Fixed human-readable text for the code" }),
  })
  .openapi("SyncError");

const CALENDAR_KEY_NOTE = ", or calendar links cannot be encrypted or read on this server now";
const INTERESTS_KEY_NOTE = ", or the interests cannot be encrypted or read on this server now (a push that carries aiInterests, or a pull while interests are stored)";

const errorResponse = (description: string) => ({ description, content: { "application/json": { schema: SyncErrorSchema } } });

const commonResponses = (keyNote: string) => ({
  401: errorResponse("unauthorized: no session, or one that has ended; sign in again"),
  403: errorResponse("subscription_required: the account has no active subscription (expired, billing retry, grace period, revoked, or none). Sync is paused; the server keeps the rows"),
  429: { ...errorResponse("rate_limited: too many requests from this network"), headers: retryAfterHeader(true) },
  500: errorResponse("internal_error: something went wrong in the API"),
  503: errorResponse(
    `auth_unavailable: accounts are not set up on this server, or the session could not be checked. entitlement_unavailable: the subscription could not be checked (a storage error, or Apple could not be asked about a subscription that looks lapsed); not a lapse. sync_unavailable: the sync store could not be read or written${keyNote}. A push is applied whole or not at all (one transaction), and sending it again is safe. Try again later`,
  ),
});

// ───────────────────────── field rules ─────────────────────────

/**
 * No control characters (C0 and C1) except tab, line feed and carriage
 * return, and no U+2028/U+2029. No `u` flag, so the spec carries the pattern
 * as written; the full rule is `hasNoHiddenCharacters`.
 */
const PLAIN = /^[^\u0000-\u0008\u000b\u000c\u000e-\u001f\u007f-\u009f\u2028\u2029]*$/;
// The address patterns carry no flags: the spec takes a pattern's source, and
// a flag reached it as a trailing "/i" inside the pattern string, which then
// matched nothing (task 235). The scheme's letters are spelled in both cases.
/** An absolute http(s) address with no white space or controls (C0, DEL, C1): a saved article's link. The full rule is `isCleanAddress`. */
const WEB_ADDRESS = /^[Hh][Tt][Tt][Pp][Ss]?:\/\/[^\s\u0000-\u001f\u007f-\u009f]+$/;
/**
 * A followed site's page or feed address: https only, as the feed route and
 * the morning refresh read nothing else (task 235). The phone stores only
 * what POST /v1/sites/resolve answered, which is https.
 */
const SITE_ADDRESS = /^[Hh][Tt][Tt][Pp][Ss]:\/\/[^\s\u0000-\u001f\u007f-\u009f]+$/;
/** A calendar link as pasted: https, http or webcal, no white space or controls. */
const CALENDAR_ADDRESS = /^(?:[Hh][Tt][Tt][Pp][Ss]?|[Ww][Ee][Bb][Cc][Aa][Ll]):\/\/[^\s\u0000-\u001f\u007f-\u009f]+$/;

/**
 * The hidden-character rule (task 233), by Unicode general category: the same
 * rule as the Google create route's title (src/routes/google-create.ts,
 * task 176), copied here rather than shared so that route is left as it is.
 * Refused anywhere in synced text:
 * - Cc, control characters (C0, DEL, C1), except tab, line feed and carriage
 *   return, which notes and list lines keep;
 * - Zl and Zp, U+2028 LINE SEPARATOR and U+2029 PARAGRAPH SEPARATOR;
 * - Cs, a lone surrogate (half of an emoji, or broken text);
 * - Cf, format characters, which are invisible and can hide or reorder text:
 *   zero-width space, word joiner, soft hyphen, BOM, the bidi marks and
 *   overrides (U+200E/F, U+202A-E, U+2066-9, U+061C), tag characters, and the
 *   rest of the category. Two exceptions, which ordinary text needs: U+200C
 *   ZERO WIDTH NON-JOINER and U+200D ZERO WIDTH JOINER directly after a
 *   letter or a mark (L, M), whatever follows (task 233: a word-final ZWJ
 *   spells a legacy Malayalam chillu, and Persian puts a ZWNJ before a space
 *   or at a word's end), or directly between two characters that are neither
 *   Cc, Cf, Cs nor space (emoji ZWJ sequences, whose emoji are symbols); and
 *   tag characters inside a subdivision flag (U+1F3F4, 1 to 6 tag digits or
 *   lower-case letters, U+E007F). A joiner with nothing before it, or after a
 *   space, a control or another format character, is refused. This is wider
 *   than the Google create route's rule, which needs a character after the
 *   joiner too.
 * Unlike a calendar event's title, synced text may be empty or only spaces
 * (an article's notes, a site with no title), so there is no "visible
 * character" half. Checked with `.refine`: a `u`-flag regex in `.regex`
 * reaches the spec as a broken pattern.
 */
const SUBDIVISION_FLAG = /\u{1F3F4}[\u{E0030}-\u{E0039}\u{E0061}-\u{E007A}]{1,6}\u{E007F}/gu;
/** One pass, so each joiner is judged by the text as sent (a joiner after another joiner has a format character before it). */
const JOINER_IN_TEXT = /(?<=[\p{L}\p{M}])[\u200c\u200d]|(?<=[^\p{Cc}\p{Cf}\p{Cs}\p{Z}\s])[\u200c\u200d](?=[^\p{Cc}\p{Cf}\p{Cs}\p{Z}\s])/gu;
const KEPT_CONTROLS = /[\t\n\r]/g;
const HIDDEN = /[\p{Cc}\p{Cf}\p{Cs}\p{Zl}\p{Zp}]/u;

/** True when `value` has no hidden character by the rule above. */
export function hasNoHiddenCharacters(value: string): boolean {
  return !HIDDEN.test(value.replace(SUBDIVISION_FLAG, "\u{1F3F4}").replace(JOINER_IN_TEXT, "").replace(KEPT_CONTROLS, ""));
}

/** An address has no exceptions: no control, format, surrogate or separator character at all (white space is refused by its pattern). */
const HIDDEN_IN_ADDRESS = /[\p{Cc}\p{Cf}\p{Cs}\p{Z}]/u;
export const isCleanAddress = (value: string) => !HIDDEN_IN_ADDRESS.test(value);

/**
 * Text of `min` to `max` UTF-16 code units, with no hidden characters. The
 * phone's limits count characters (Swift `Character`s); each cap here is
 * twice the phone's limit where it has one, so text of the phone's length
 * passes unless most of its characters take more than two units (emoji
 * sequences, some Indic clusters). The phone must still clip what it pushes to
 * these caps (counted in UTF-16, `String.utf16.count`), or that push is a 400.
 */
const text = (min: number, max: number) => z.string().min(min).max(max).regex(PLAIN).refine(hasNoHiddenCharacters);
/** An address of at most 2048 UTF-16 units: `pattern` and the hidden-character rule. */
const address = (pattern: RegExp) => z.string().min(1).max(2048).regex(pattern).refine(isCleanAddress);
const time = () => z.number().int().min(MIN_TIME).max(MAX_TIME);
const rowId = () =>
  z.string().regex(UUID_PATTERN).openapi({ description: "The row's UUID, either case (answers use lower case)", example: "bf5c04cb-06dd-55d8-9ea4-8d5a5d696974" });
const updatedAt = () =>
  time().openapi({
    description: `When the phone made this change, Unix milliseconds (${MIN_TIME} or later; a starter row the person has not touched carries exactly ${MIN_TIME}). Held to the server's clock when ahead of it. The later change wins; a deletion wins a tie`,
    example: 1795900000000,
  });
const deleted = () =>
  z.boolean().optional().openapi({ description: "True to delete the row. A deletion carries only id, updatedAt and deleted; it is kept as a tombstone so other phones remove the row too" });

/**
 * A word from a fixed set in a pull answer, typed as a plain nullable string:
 * an enum that allows null is not a shape the Swift generator is known to
 * take, and the push side already checks the set.
 */
const nullableWord = (words: string) => z.string().nullable().openapi({ description: `${words}; null on a deletion` });

/** A collection's fields, in the API's names, each with its push rule and its column. */
type FieldSpec = { name: string; column: string; schema: z.ZodType; pull: z.ZodType; required: boolean };

const field = (name: string, column: string, schema: z.ZodType, pull: z.ZodType, required = true): FieldSpec => ({ name, column, schema, pull, required });

const CALENDAR_FIELDS: FieldSpec[] = [
  field("name", "name", text(1, 200).openapi({ description: "What the person calls the calendar, 1 to 200 UTF-16 units (the phone has no limit of its own yet)" }), z.string().nullable().openapi({ description: "Null on a deletion" })),
  field(
    "url",
    "url_ciphertext",
    address(CALENDAR_ADDRESS).openapi({ description: "The link as pasted (https, http or webcal), at most 2048 UTF-16 units, no white space, control or invisible format characters. A credential: stored encrypted, never logged" }),
    z.string().nullable().openapi({ description: "The link; null on a deletion" }),
  ),
  field("createdAt", "created_at", time().openapi({ description: "When it was added, Unix ms" }), z.number().int().nullable()),
];

const SITE_FIELDS: FieldSpec[] = [
  field(
    "url",
    "url",
    address(SITE_ADDRESS).openapi({ description: "The page address in resolve's normal form, exactly as the phone stores it: https only, at most 2048 UTF-16 units. The row's id must be its UUIDv5 (see the description)" }),
    z.string().nullable(),
  ),
  field("title", "title", text(0, 240).openapi({ description: "The site's name, at most 240 UTF-16 units (the phone keeps 120 characters)" }), z.string().nullable()),
  field("category", "category", text(0, 100).openapi({ description: "The person's category, at most 100 UTF-16 units (the phone keeps 24 characters)" }), z.string().nullable()),
  field("mode", "mode", z.enum(["feed", "links"]).openapi({ description: "feed: read feedUrl; links: read the page's article links" }), nullableWord("feed or links")),
  field("feedUrl", "feed_url", address(SITE_ADDRESS).nullable().openapi({ description: "The feed address in feed mode (https only), else null" }), z.string().nullable()),
  field("createdAt", "created_at", time().openapi({ description: "When it was added, Unix ms" }), z.number().int().nullable()),
];

const SAVED_FIELDS: FieldSpec[] = [
  field(
    "link",
    "link",
    address(WEB_ADDRESS).openapi({ description: "The article's address, exactly as the phone stores it, at most 2048 UTF-16 units. The row's id must be its UUIDv5 (see the description)" }),
    z.string().nullable(),
  ),
  field("title", "title", text(0, 600).openapi({ description: "Headline, at most 600 UTF-16 units (the phone keeps 300 characters)" }), z.string().nullable()),
  field("source", "source", text(0, 240).openapi({ description: "Publication name, at most 240 UTF-16 units (the phone keeps 120 characters)" }), z.string().nullable()),
  field("published", "published", z.number().int().min(0).max(MAX_TIME).openapi({ description: "Publication time (or first seen), Unix ms" }), z.number().int().nullable()),
  field("dateSource", "date_source", z.enum(["published", "first_seen"]), nullableWord("published or first_seen")),
  field("excerpt", "excerpt", text(0, 1200).nullable().openapi({ description: "At most 1200 UTF-16 units (the phone keeps 600 characters), or null" }), z.string().nullable(), false),
  field("category", "category", text(0, 200).openapi({ description: "The category when saved, at most 200 UTF-16 units (the phone keeps a category of 24 characters, or for an AI-found article its interest of 80 code points)" }), z.string().nullable()),
  field("notes", "notes", text(0, 4000).openapi({ description: "The person's notes, at most 4000 UTF-16 units (the phone allows 2000 characters); tab and line breaks allowed" }), z.string().nullable()),
  field("savedAt", "saved_at", time().openapi({ description: "When it was saved, Unix ms" }), z.number().int().nullable()),
  field("origin", "origin", z.enum(["site", "ai"]).openapi({ description: "site: from a followed site; ai: found by AI search (keeps its label after AI is off)" }), nullableWord("site or ai")),
  field("interest", "interest", text(0, 200).nullable().openapi({ description: "For an AI-found article, the interest it matched (the phone keeps 80 code points), at most 200 UTF-16 units; else null" }), z.string().nullable(), false),
];

const LIST_FIELDS: FieldSpec[] = [
  field("kind", "kind", z.enum(["do", "get"]).openapi({ description: "Which list" }), nullableWord("do or get")),
  field("title", "title", text(1, 1000).openapi({ description: "The line as typed, 1 to 1000 UTF-16 units (the phone has no limit of its own yet); tab and line breaks allowed" }), z.string().nullable()),
  field("isDone", "is_done", z.boolean(), z.boolean().nullable()),
  field("createdAt", "created_at", time().openapi({ description: "When it was added, Unix ms" }), z.number().int().nullable()),
];

// ───────────────────────── the collections ─────────────────────────

type Collection = {
  name: SyncTableName;
  path: string;
  /** For OpenAPI names: "CalendarLink", "Site"... */
  title: string;
  fields: FieldSpec[];
  /** The field whose UUIDv5 the id must be, if any. */
  idFrom?: string;
  /** Needs SYNC_ENCRYPTION_KEY. */
  encrypted?: boolean;
  description: string;
};

const COLLECTIONS: Collection[] = [
  {
    name: "calendarLinks",
    path: "/v1/sync/calendar-links",
    title: "CalendarLink",
    fields: CALENDAR_FIELDS,
    encrypted: true,
    description: `Pasted calendar links (Google Calendar connections are not synced). At most ${SYNC_TABLES.calendarLinks.cap} per account. The id is any UUID. The link is a credential: stored encrypted, sent only in these bodies`,
  },
  {
    name: "sites",
    path: "/v1/sync/sites",
    title: "Site",
    fields: SITE_FIELDS,
    idFrom: "url",
    description: `Followed sites. At most ${SYNC_TABLES.sites.cap} per account. The id must be the UUIDv5 (SHA-1, RFC 9562) of url in the namespace 30e52bf9-b327-4203-8d86-34699adc1d77, so one page followed on two phones is one row (the three starter sites included)`,
  },
  {
    name: "savedItems",
    path: "/v1/sync/saved-items",
    title: "SavedItem",
    fields: SAVED_FIELDS,
    idFrom: "link",
    description: `Saved articles with the person's notes. At most ${SYNC_TABLES.savedItems.cap} per account. The id must be the UUIDv5 (SHA-1, RFC 9562) of link in the namespace 30e52bf9-b327-4203-8d86-34699adc1d77, so one article saved on two phones is one row`,
  },
  {
    name: "listItems",
    path: "/v1/sync/list-items",
    title: "ListItem",
    fields: LIST_FIELDS,
    description: `Do and Get list lines. At most ${SYNC_TABLES.listItems.cap} per account. The id is any UUID; the two starter items use fixed ids: bf5c04cb-06dd-55d8-9ea4-8d5a5d696974 ("Go outside", do) and 91928e8f-224c-5416-8417-78246ee4e83f ("Concert tickets", get)`,
  },
];

const OUTCOME_DESCRIPTION =
  "applied: stored. stale: the server holds a change as new or newer; pull to get it. limit_reached: a new row past this collection's limit per account; not stored (the rest of the push was)";

function pushRowSchema(collection: Collection) {
  const shape: Record<string, z.ZodType> = { id: rowId(), updatedAt: updatedAt(), deleted: deleted() };
  for (const spec of collection.fields) shape[spec.name] = spec.schema.optional();
  return z
    .strictObject(shape)
    .superRefine((row, ctx) => {
      const present = collection.fields.filter((spec) => (row as Record<string, unknown>)[spec.name] !== undefined);
      if ((row as { deleted?: boolean }).deleted === true) {
        if (present.length > 0) ctx.addIssue({ code: "custom", message: "a deletion carries no content" });
      } else if (collection.fields.some((spec) => spec.required && (row as Record<string, unknown>)[spec.name] === undefined)) {
        ctx.addIssue({ code: "custom", message: "a live row carries every field" });
      }
    })
    .openapi(`Sync${collection.title}Change`, {
      description: `One change: a live row with every field (optional ones may be null or left out), or a deletion with only id, updatedAt and deleted: true`,
    });
}

function pushRequestSchema(collection: Collection) {
  return z
    .strictObject({
      rows: z
        .array(pushRowSchema(collection))
        .min(1)
        .max(MAX_PUSH_ROWS)
        .refine((rows) => new Set(rows.map((row) => String((row as { id: string }).id).toLowerCase())).size === rows.length, { message: "each id once" })
        .openapi({ description: `1 to ${MAX_PUSH_ROWS} changes, each id once. The whole body must also fit in 64 KB` }),
    })
    .openapi(`Sync${collection.title}Push`);
}

const PushResultSchema = z
  .object({
    id: z.string().openapi({ description: "The row's id, lower case" }),
    outcome: z.enum(["applied", "stale", "limit_reached"]).openapi({ description: OUTCOME_DESCRIPTION }),
  })
  .openapi("SyncPushResult");

const PushAnswerSchema = z
  .object({ results: z.array(PushResultSchema).openapi({ description: "One per row, in the order sent" }) })
  .openapi("SyncPushAnswer");

function pullRowSchema(collection: Collection) {
  const shape: Record<string, z.ZodType> = {
    id: z.string().openapi({ description: "The row's UUID, lower case" }),
    updatedAt: z.number().int().openapi({ description: "The time of the change that won, Unix ms (as stored: held to the server's clock)" }),
    deleted: z.boolean().openapi({ description: "True for a deletion (a tombstone): every other field is null; remove the row" }),
  };
  for (const spec of collection.fields) shape[spec.name] = spec.pull;
  return z.object(shape).openapi(`Sync${collection.title}`);
}

function pullAnswerSchema(collection: Collection) {
  return z
    .object({
      rows: z.array(pullRowSchema(collection)).openapi({ description: `Rows changed after the cursor, in the server's order of writes: at most limit rows and, past the first row, at most ${MAX_PULL_PAGE_BYTES} bytes of row JSON` }),
      cursor: z.string().openapi({ description: "Send this as cursor next time, exactly as given (an opaque string). Unchanged when nothing has changed", example: "42.0" }),
      more: z.boolean().openapi({ description: `True when there may be more rows after this page (it holds limit rows, or it stopped early at the page's byte budget of ${MAX_PULL_PAGE_BYTES} bytes of rows): ask again at once with the new cursor` }),
      reset: z.boolean().openapi({
        description:
          "True when the cursor cannot be continued (deletions this phone has not seen were dropped: it has been away longer than they are kept, 90 days, or past the limit on kept deletions; or the server holds less than the cursor says): no rows, cursor \"0\"; pull again from \"0\" to the end. After EVERY full pull from \"0\" (the first one, one after a reset, or any other), remove every synced row of this collection that the pull did not return: dropped deletions are not in it, so a row deleted on another phone would otherwise stay",
      }),
    })
    .openapi(`Sync${collection.title}Page`);
}

const PullQuerySchema = z.object({
  cursor: z
    .string()
    .refine((text) => parseCursor(text) !== null)
    .optional()
    .openapi({ param: { name: "cursor", in: "query" }, description: "The cursor of the last page pulled, exactly as the server gave it; \"0\" or left out to start from the beginning", example: "0" }),
  limit: z
    .string()
    .regex(/^[1-9]\d{0,2}$/)
    .refine((value) => Number(value) <= MAX_PULL_ROWS)
    .optional()
    .openapi({ param: { name: "limit", in: "query" }, description: `Rows per page, 1 to ${MAX_PULL_ROWS}; default ${DEFAULT_PULL_ROWS}`, example: "100" }),
});

// ───────────────────────── the app ─────────────────────────

export const sync = new OpenAPIHono<{ Bindings: CloudflareBindings; Variables: SessionVariables }>({
  // A fixed message: the validator's report could quote the body, a calendar link included.
  defaultHook: (result, c) => {
    if (!result.success) return c.json(INVALID_REQUEST, 400, NO_STORE);
  },
});

sync.onError((error, c) => {
  if (error instanceof HTTPException && (error.status === 400 || error.status === 415)) return c.json(INVALID_REQUEST, 400, NO_STORE);
  console.error("sync: unexpected error");
  return c.json(INTERNAL_ERROR, 500, NO_STORE);
});

/** Session, then the re-check of a lapsed-looking row with Apple, then an active subscription of either tier. */
const gate = () => [requireSession, recheckLapsedRenewal, requireEntitlement];

type SyncContext = Context<{ Bindings: CloudflareBindings; Variables: SessionVariables }>;

/** The session's user ID, which every statement is scoped by. */
function sessionUser(c: SyncContext): string | null {
  const userId = c.get("userId");
  return typeof userId === "string" && userId.length > 0 ? userId : null;
}

for (const collection of COLLECTIONS) {
  const PushRequest = pushRequestSchema(collection);
  const PullAnswer = pullAnswerSchema(collection);
  const keyNote = collection.encrypted ? " Needs the server's calendar-link key: without it, 503 sync_unavailable." : "";

  const pullRoute = createRoute({
    method: "get",
    path: collection.path,
    operationId: `getSync${collection.title}s`,
    summary: `Pull ${collection.title} rows changed since a cursor (subscribers only)`,
    description: `${collection.description}. Needs a session and an active subscription of either plan. Page with cursor until more is false.${keyNote}`,
    security: [{ bearerAuth: [] }],
    middleware: gate(),
    request: { query: PullQuerySchema },
    responses: {
      200: { description: "One page of changes", content: { "application/json": { schema: PullAnswer } } },
      400: errorResponse("invalid_request: a cursor that is not one the server gives, or a limit that is not a whole number from 1 to 200"),
      ...commonResponses(collection.encrypted ? CALENDAR_KEY_NOTE : ""),
    },
  });

  const pushRoute = createRoute({
    method: "post",
    path: collection.path,
    operationId: `postSync${collection.title}s`,
    summary: `Push ${collection.title} changes (subscribers only)`,
    description: `${collection.description}. Needs a session and an active subscription of either plan. Each row is merged by its own updatedAt: the later change wins and a deletion wins a tie; a row the server already holds newer is reported stale and left as it is.${keyNote}`,
    security: [{ bearerAuth: [] }],
    middleware: gate(),
    request: { body: { required: true, content: { "application/json": { schema: PushRequest } } } },
    responses: {
      200: { description: "What happened to each row", content: { "application/json": { schema: PushAnswerSchema } } },
      400: errorResponse(
        `invalid_request: a body that is not JSON or not sent as application/json, no rows or more than ${MAX_PUSH_ROWS}, an id sent twice, a field missing, of the wrong shape, too long or not listed, a deletion carrying content${collection.idFrom ? `, or an id that is not the UUIDv5 of ${collection.idFrom}` : ""}. Nothing was stored`,
      ),
      ...commonResponses(collection.encrypted ? CALENDAR_KEY_NOTE : ""),
    },
  });

  sync.openapi(pullRoute, async (c) => {
    c.header("cache-control", "no-store");
    const userId = sessionUser(c);
    if (!userId) return c.json(UNAUTHORIZED, 401);
    const query = c.req.valid("query") as { cursor?: string; limit?: string };
    const cursor = parseCursor(query.cursor ?? "0");
    const limit = Number(query.limit ?? String(DEFAULT_PULL_ROWS));
    if (!cursor || !Number.isInteger(limit) || limit < 1 || limit > MAX_PULL_ROWS) return c.json(INVALID_REQUEST, 400);
    let key: CryptoKey | null = null;
    if (collection.encrypted) {
      key = await calendarLinkKey(c.env);
      if (!key) {
        console.error("sync: SYNC_ENCRYPTION_KEY is not set or not 32 bytes");
        return c.json(SYNC_UNAVAILABLE, 503);
      }
    }
    let page: Awaited<ReturnType<typeof pullRows>>;
    try {
      page = await pullRows(c.env.DB, collection.name, userId, cursor, limit);
    } catch {
      console.error("sync: reading failed");
      return c.json(SYNC_UNAVAILABLE, 503);
    }
    let rows: Record<string, unknown>[];
    try {
      rows = await Promise.all(page.rows.map((row) => toApiRow(collection, row, userId, key)));
    } catch {
      console.error("sync: a stored calendar link could not be decrypted");
      return c.json(SYNC_UNAVAILABLE, 503);
    }
    // The byte budget (task 233): stop before the row that would pass it, keeping at least one.
    const kept = rowsWithinBudget(rows, MAX_PULL_PAGE_BYTES);
    if (kept < rows.length) {
      const last = page.rows[kept - 1]!;
      return c.json({ rows: rows.slice(0, kept), cursor: formatCursor({ revision: last.revision, floor: page.cursor.floor }), more: true, reset: false } as never, 200);
    }
    return c.json({ rows, cursor: formatCursor(page.cursor), more: page.more, reset: page.reset } as never, 200);
  });

  sync.openapi(pushRoute, async (c) => {
    c.header("cache-control", "no-store");
    if (!isJsonContentType(c.req.header("content-type"))) return c.json(INVALID_REQUEST, 400);
    const userId = sessionUser(c);
    if (!userId) return c.json(UNAUTHORIZED, 401);
    const body = c.req.valid("json") as { rows?: Record<string, unknown>[] } | undefined;
    if (!body || !Array.isArray(body.rows)) return c.json(INVALID_REQUEST, 400);

    // Content-derived ids (sites, saved items): the id must be the UUIDv5 of the field.
    if (collection.idFrom) {
      for (const row of body.rows) {
        if (row.deleted === true) continue;
        const expected = await uuidV5(String(row[collection.idFrom]));
        if (String(row.id).toLowerCase() !== expected) return c.json(INVALID_REQUEST, 400);
      }
    }
    let key: CryptoKey | null = null;
    if (collection.encrypted) {
      key = await calendarLinkKey(c.env);
      if (!key) {
        console.error("sync: SYNC_ENCRYPTION_KEY is not set or not 32 bytes");
        return c.json(SYNC_UNAVAILABLE, 503);
      }
    }

    const now = Date.now();
    let rows: PushRow[];
    try {
      rows = await Promise.all(body.rows.map((row) => toPushRow(collection, row, userId, key, now)));
    } catch {
      console.error("sync: a calendar link could not be encrypted");
      return c.json(SYNC_UNAVAILABLE, 503);
    }
    try {
      const results = await pushRows(c.env.DB, collection.name, userId, rows, now);
      return c.json({ results }, 200);
    } catch {
      console.error("sync: writing failed");
      return c.json(SYNC_UNAVAILABLE, 503);
    }
  });
}

/**
 * How many of `rows`, from the first, fit in `budget` bytes as one JSON array
 * (UTF-8: the brackets, each row as serialized, the commas between them); at
 * least one when there is any.
 */
export function rowsWithinBudget(rows: readonly unknown[], budget: number): number {
  const encoder = new TextEncoder();
  let used = 2; // "[" and "]"
  for (let i = 0; i < rows.length; i++) {
    used += encoder.encode(JSON.stringify(rows[i])).length + (i > 0 ? 1 : 0);
    if (used > budget && i > 0) return i;
  }
  return rows.length;
}

/** A checked push row as column values; the calendar link encrypted for this account and row. */
async function toPushRow(collection: Collection, row: Record<string, unknown>, userId: string, key: CryptoKey | null, now: number): Promise<PushRow> {
  const id = String(row.id).toLowerCase();
  const deletedRow = row.deleted === true;
  const values: Record<string, string | number | null> = {};
  if (!deletedRow) {
    for (const spec of collection.fields) {
      const value = row[spec.name];
      if (collection.encrypted && spec.column === "url_ciphertext") {
        if (!key) throw new SyncCryptoError();
        values[spec.column] = await encryptCalendarLink(key, userId, id, String(value));
      } else if (typeof value === "boolean") {
        values[spec.column] = value ? 1 : 0;
      } else {
        values[spec.column] = value === undefined ? null : (value as string | number | null);
      }
    }
  }
  return { id, updatedAt: heldToServerClock(Number(row.updatedAt), now), deleted: deletedRow, values };
}

/** A stored row in the API's names; the calendar link decrypted. Throws SyncCryptoError when a link does not decrypt. */
async function toApiRow(collection: Collection, row: StoredRow, userId: string, key: CryptoKey | null): Promise<Record<string, unknown>> {
  const out: Record<string, unknown> = { id: row.id, updatedAt: row.updatedAt, deleted: row.deletedAt !== null };
  for (const spec of collection.fields) {
    const value = row.deletedAt !== null ? null : (row.values[spec.column] ?? null);
    if (collection.encrypted && spec.column === "url_ciphertext") {
      out[spec.name] = value === null ? null : await decryptCalendarLink(key as CryptoKey, userId, row.id, String(value));
    } else if (spec.column === "is_done") {
      out[spec.name] = value === null ? null : (value as unknown) === 1 || (value as unknown) === true;
    } else {
      out[spec.name] = value;
    }
  }
  return out;
}

// ───────────────────────── settings ─────────────────────────

/**
 * The interests text's cap in UTF-16 units (task 244). The phone keeps the
 * text exactly as typed, with no cap of its own, and uses at most 20
 * interests of at most 400 UTF-16 units each as sent (InterestList in
 * ios/Seasign/AISearch/AIRules.swift; 80 code points after cleaning): 8000
 * holds twenty of those with room for their commas, and any text the phone
 * can use cleaned and joined with ", " (at most 20 x 160 units plus 38).
 * About 24 KB of JSON at worst, inside the 64 KB body cap.
 */
export const INTERESTS_MAX_UTF16 = 8000;

/** The setting that is encrypted at rest. */
const ENCRYPTED_SETTING: SyncedSettingKey = "aiInterests";

const SETTING_VALUES: Record<SyncedSettingKey, z.ZodType> = {
  zip: z
    .string()
    .regex(/^\d{5}$/)
    .nullable()
    .openapi({ description: "The 5-digit US zip Today follows; null when the person removed it" }),
  hudHue: z.number().min(0).max(360).nullable().openapi({ description: "The HUD accent's hue in degrees (0 to 360); null is the default orange-red" }),
  hudLightness: z.number().min(0).max(1).nullable().openapi({ description: "How far the accent is mixed toward white, 0 to 1; null is 0" }),
  aiMode: z.enum(["my_list", "ai_search"]).openapi({
    description:
      "The AI pill's stored choice: my_list (Use My List, the phone's default) or ai_search (Let AI Search). Data only: it never starts or permits a search; POST /v1/discover checks the account itself, and a phone shows AI search only while it may run there",
  }),
  // `.max` alone counts code points in this Zod (4.6: a string over the cap in
  // UTF-16 units is measured again by code points), so the units are checked too.
  aiInterests: text(0, INTERESTS_MAX_UTF16)
    .refine((value: string) => value.length <= INTERESTS_MAX_UTF16)
    .openapi({
    description: `The interests exactly as typed (comma-separated; empty for none), at most ${INTERESTS_MAX_UTF16} UTF-16 units, no hidden characters (tab and line breaks allowed). Stored encrypted, never logged`,
  }),
};

const settingEntry = (key: SyncedSettingKey) =>
  z
    .strictObject({ value: SETTING_VALUES[key], updatedAt: updatedAt() })
    .openapi(`SyncSetting${key[0]!.toUpperCase()}${key.slice(1)}`, { description: "One setting with the phone's time of its last change" });

const settingsShape = Object.fromEntries(SYNCED_SETTING_KEYS.map((key) => [key, settingEntry(key).optional()])) as unknown as Record<SyncedSettingKey, z.ZodOptional<z.ZodType>>;

const SettingsPushSchema = z
  .strictObject(settingsShape)
  .refine((body) => Object.values(body).some((entry) => entry !== undefined), { message: "at least one setting" })
  .openapi("SyncSettingsPush", { description: "Any of the synced settings, each with its own updatedAt; at least one" });

const SettingsSchema = z
  .object(settingsShape)
  .openapi("SyncSettings", { description: "Every synced setting the account has stored; one left out has never been synced (use the phone's own)" });

const SettingsPushAnswerSchema = z
  .object({
    results: z.array(
      z
        .object({
          key: z.enum(SYNCED_SETTING_KEYS).openapi({ description: "The setting" }),
          outcome: z.enum(["applied", "stale"]).openapi({ description: "applied: stored. stale: the server holds a change as new or newer; pull to get it" }),
        })
        .openapi("SyncSettingResult"),
    ),
  })
  .openapi("SyncSettingsPushAnswer");

const SETTINGS_DESCRIPTION =
  "The settings that follow the person across phones: zip, hudHue, hudLightness, aiMode, aiInterests. Each is merged by its own updatedAt (the later change wins). aiMode and aiInterests are data only: syncing them never starts or permits an AI search. aiInterests is stored encrypted. Device-only settings (the voice, the confirmation that AI search shares interests, this phone's AI search state) are not synced";

sync.openapi(
  createRoute({
    method: "get",
    path: "/v1/sync/settings",
    operationId: "getSyncSettings",
    summary: "Pull the synced settings (subscribers only)",
    description: `${SETTINGS_DESCRIPTION}. Needs a session and an active subscription of either plan. Always the whole set; no cursor`,
    security: [{ bearerAuth: [] }],
    middleware: gate(),
    responses: {
      200: { description: "The stored settings", content: { "application/json": { schema: SettingsSchema } } },
      ...commonResponses(INTERESTS_KEY_NOTE),
    },
  }),
  async (c) => {
    c.header("cache-control", "no-store");
    const userId = sessionUser(c);
    if (!userId) return c.json(UNAUTHORIZED, 401);
    let stored: Awaited<ReturnType<typeof pullSettings>>;
    try {
      stored = await pullSettings(c.env.DB, userId);
    } catch {
      console.error("sync: reading settings failed");
      return c.json(SYNC_UNAVAILABLE, 503);
    }
    const out: Record<string, { value: unknown; updatedAt: number }> = {};
    for (const entry of stored) {
      let value = entry.value;
      if (entry.key === ENCRYPTED_SETTING) {
        // Stored interests that cannot be read are a fixed 503, as a calendar
        // link is: left out, the phone would take them for never synced.
        const key = await syncEncryptionKey(c.env);
        if (!key) {
          console.error("sync: SYNC_ENCRYPTION_KEY is not set or not 32 bytes");
          return c.json(SYNC_UNAVAILABLE, 503);
        }
        try {
          value = await decryptSyncSetting(key, userId, ENCRYPTED_SETTING, String(value));
        } catch {
          console.error("sync: stored interests could not be decrypted");
          return c.json(SYNC_UNAVAILABLE, 503);
        }
      }
      // Only values that pass today's rule are answered.
      if (SETTING_VALUES[entry.key].safeParse(value).success) out[entry.key] = { value, updatedAt: entry.updatedAt };
    }
    return c.json(out as never, 200);
  },
);

sync.openapi(
  createRoute({
    method: "post",
    path: "/v1/sync/settings",
    operationId: "postSyncSettings",
    summary: "Push changed settings (subscribers only)",
    description: `${SETTINGS_DESCRIPTION}. Needs a session and an active subscription of either plan`,
    security: [{ bearerAuth: [] }],
    middleware: gate(),
    request: { body: { required: true, content: { "application/json": { schema: SettingsPushSchema } } } },
    responses: {
      200: { description: "What happened to each setting sent", content: { "application/json": { schema: SettingsPushAnswerSchema } } },
      400: errorResponse("invalid_request: a body that is not JSON or not sent as application/json, no setting, a setting not listed, or a value of the wrong shape, too long or with a hidden character. Nothing was stored"),
      ...commonResponses(INTERESTS_KEY_NOTE),
    },
  }),
  async (c) => {
    c.header("cache-control", "no-store");
    if (!isJsonContentType(c.req.header("content-type"))) return c.json(INVALID_REQUEST, 400);
    const userId = sessionUser(c);
    if (!userId) return c.json(UNAUTHORIZED, 401);
    const body = c.req.valid("json") as Partial<Record<SyncedSettingKey, { value: unknown; updatedAt: number }>> | undefined;
    if (!body || typeof body !== "object") return c.json(INVALID_REQUEST, 400);
    const now = Date.now();
    const writes: SettingWrite[] = [];
    for (const key of SYNCED_SETTING_KEYS) {
      const entry = body[key];
      if (entry) writes.push({ key, value: entry.value, updatedAt: heldToServerClock(entry.updatedAt, now) });
    }
    if (writes.length === 0) return c.json(INVALID_REQUEST, 400);
    // The interests reach the store only as ciphertext; without the key nothing of the push is stored.
    const interests = writes.find((write) => write.key === ENCRYPTED_SETTING);
    if (interests) {
      const key = await syncEncryptionKey(c.env);
      if (!key) {
        console.error("sync: SYNC_ENCRYPTION_KEY is not set or not 32 bytes");
        return c.json(SYNC_UNAVAILABLE, 503);
      }
      try {
        interests.value = await encryptSyncSetting(key, userId, ENCRYPTED_SETTING, String(interests.value));
      } catch {
        console.error("sync: interests could not be encrypted");
        return c.json(SYNC_UNAVAILABLE, 503);
      }
    }
    try {
      return c.json({ results: await pushSettings(c.env.DB, userId, writes, now) }, 200);
    } catch {
      console.error("sync: writing settings failed");
      return c.json(SYNC_UNAVAILABLE, 503);
    }
  },
);
