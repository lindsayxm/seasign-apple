import { OpenAPIHono, createRoute, z } from "@hono/zod-openapi";
import type { Context } from "hono";
import { HTTPException } from "hono/http-exception";
import { requireEntitlement } from "../lib/entitlements.ts";
import { hasNoHiddenCharacters, isCleanAddress } from "../lib/hidden-characters.ts";
import { retryAfterHeader } from "../lib/rate-limit.ts";
import { recheckLapsedRenewal } from "../lib/renewal-recheck.ts";
import { requireSession, type SessionVariables } from "../lib/session.ts";
import { CHANNEL_ID, LISTEN_KINDS, OPENS_IN, PLAYLIST_ID, checkedLink, type ListenKind } from "../lib/listen.ts";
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
  START_CURSOR,
  formatCursor,
  formatEpoch,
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
//   GET/POST /v1/sync/listen-links   (task 249)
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
// AI search. POST /v1/discover runs only on a key the person sends in that
// request (THE HARD RULE since task 255: Seasign never pays for AI; the server
// holds no AI key) and takes its interests from its own request body. The
// interests are the person's own words: encrypted at rest with the calendar
// links' key (src/lib/sync-crypto.ts, their own additional data), never
// logged, never quoted in an error. Without the key (or with another one), a
// settings push that carries them is 503 sync_unavailable; a settings pull
// leaves them out and names them in `unreadable`, and the other settings
// still sync (task 241).
//
// NOT SYNCED, on purpose:
// - Google Calendar: the refresh token stays in the phone's Keychain, the
//   connection state and the chosen calendars stay on the phone (each phone
//   connects itself; a token on the server would be a credential to Google).
// - `aiSharingConfirmed`, the person's confirmation on a phone that AI search
//   sends their interests to the provider they chose: asked on each phone.
// - The settings `voiceIdentifier` (voices are installed per phone),
//   `aiLastSentAt`, `aiKeyRefused`, `aiLastProblemRaw` (this phone's own
//   search state), and `aiProviderRaw` and `aiDailyCap` (the provider and the
//   cap belong with the key, which stays in each phone's Keychain;
//   plans/2026-12-01-free-app-own-ai-key.md). A saved item's `providerRaw`
//   likewise.
// - The person's AI key: never, anywhere on the server (task 255).
// - The day's AI search count (`SearchCount`): each phone counts its own
//   searches against its cap; the server counts nothing since task 255.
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
const INTERESTS_KEY_NOTE = ", or the interests cannot be encrypted on this server now (a push that carries aiInterests)";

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
 * as written; the full rule is `isCleanText`.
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
 * Synced text follows the shared hidden-character rule
 * (src/lib/hidden-characters.ts, also the Google create route's title rule)
 * with both allowances: tab and line breaks, which notes and list lines keep,
 * and the direction marks U+200E, U+200F and U+061C, which mixed Hebrew or
 * Arabic and Latin text uses (task 235). Unlike a calendar event's title,
 * synced text may be empty or only spaces (an article's notes, a site with no
 * title), so there is no "visible character" half. Addresses take no
 * exceptions (`isCleanAddress`).
 */
const isCleanText = (value: string) => hasNoHiddenCharacters(value, { lineBreaks: true, directionMarks: true });

/**
 * Text of `min` to `max` UTF-16 code units, with no hidden characters. The
 * phone's limits count characters (Swift `Character`s); each cap here is
 * twice the phone's limit where it has one, so text of the phone's length
 * passes unless most of its characters take more than two units (emoji
 * sequences, some Indic clusters). The phone must still clip what it pushes to
 * these caps (counted in UTF-16, `String.utf16.count`), or that push is a 400.
 *
 * Zod's `.max()` (4.6) counts code points, not UTF-16 units, so a text of
 * astral characters (emoji) could reach twice the cap; the `.length` check
 * (UTF-16 units in JavaScript) makes the cap mean what it says (task 241).
 * `.max()` stays for the spec's maxLength. The minimum (0 or 1) means the
 * same in either count.
 */
const text = (min: number, max: number) =>
  z
    .string()
    .min(min)
    .max(max)
    .refine((value) => value.length <= max)
    .regex(PLAIN)
    .refine(isCleanText);
/** An address of at most 2048 UTF-16 units (`.length`, as in `text`): `pattern` and the hidden-character rule. */
const address = (pattern: RegExp) =>
  z
    .string()
    .min(1)
    .max(2048)
    .refine((value) => value.length <= 2048)
    .regex(pattern)
    .refine(isCleanAddress);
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

/**
 * A listen link's canonical form (task 249), as POST /v1/listen/resolve
 * answers it: a channel ID, a playlist ID, or a podcast feed's https address.
 * Which of the three must match `kind` (`listenLinkFits`). No flags, for the spec.
 */
const LISTEN_CANONICAL = /^(?:[A-Za-z0-9_-]{2,64}|[Hh][Tt][Tt][Pp][Ss]:\/\/[^\s\u0000-\u001f\u007f-\u009f]+)$/;

const LISTEN_FIELDS: FieldSpec[] = [
  field(
    "kind",
    "kind",
    z.enum(LISTEN_KINDS).openapi({ description: "youtube_channel, youtube_playlist or podcast, as /v1/listen/resolve answered it" }),
    nullableWord("youtube_channel, youtube_playlist or podcast"),
  ),
  field(
    "canonical",
    "canonical",
    address(LISTEN_CANONICAL).openapi({
      description:
        "As /v1/listen/resolve answered it, exactly: the channel ID (UC and 22 characters) for youtube_channel, the playlist ID for youtube_playlist (not starting with UC), the feed's https address for podcast; at most 2048 UTF-16 units. The row's id must be its UUIDv5 (see the description)",
    }),
    z.string().nullable(),
  ),
  field(
    "opensIn",
    "opens_in",
    // A nullable string checked against the set, not a nullable enum (see `nullableWord`).
    z
      .string()
      .nullable()
      .refine((value) => value === null || (OPENS_IN as readonly string[]).includes(value))
      .openapi({ description: "youtube_playlist only: youtube or youtube_music, as resolve answered it (null or left out means youtube). Null or left out for the other kinds" }),
    z.string().nullable().openapi({ description: "youtube or youtube_music for a playlist; null otherwise and on a deletion" }),
    false,
  ),
  field("name", "name", text(0, 240).openapi({ description: "The name resolve answered (channel, playlist owner or podcast), at most 240 UTF-16 units (resolve gives at most 120)" }), z.string().nullable()),
  field("createdAt", "created_at", time().openapi({ description: "When it was added, Unix ms" }), z.number().int().nullable()),
];

/** Whether /v1/listen/feed would read this link (`checkedLink` throws when it would refuse it). */
function fitsFeedRoute(kind: ListenKind, canonical: string): boolean {
  try {
    checkedLink(kind, canonical);
    return true;
  } catch {
    return false;
  }
}

/** A live listen link's canonical form is the shape its kind reads, and only a playlist says where it opens. */
function listenLinkFits(row: Record<string, unknown>): boolean {
  const canonical = String(row.canonical);
  const opensIn = row.opensIn ?? null;
  switch (row.kind) {
    case "youtube_channel":
      return CHANNEL_ID.test(canonical) && opensIn === null;
    case "youtube_playlist":
      return PLAYLIST_ID.test(canonical);
    case "podcast":
      // The feed route's own check (task 251): https on a public host, no
      // port or credentials, not a YouTube-family host.
      return /^https:\/\//i.test(canonical) && opensIn === null && fitsFeedRoute("podcast", canonical);
    default:
      return false;
  }
}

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
  /** A rule across a live row's fields, checked with the others (a failure is the fixed 400). */
  fits?: (row: Record<string, unknown>) => boolean;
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
  {
    name: "listenLinks",
    path: "/v1/sync/listen-links",
    title: "ListenLink",
    fields: LISTEN_FIELDS,
    idFrom: "canonical",
    fits: listenLinkFits,
    description: `Listen links: YouTube channels, YouTube playlists and podcast feeds (task 249). At most ${SYNC_TABLES.listenLinks.cap} per account. The id must be the UUIDv5 (SHA-1, RFC 9562) of canonical in the namespace 30e52bf9-b327-4203-8d86-34699adc1d77, so one link added on two phones is one row. canonical must be the shape its kind reads, and opensIn is set only for a playlist`,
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
      } else if (collection.fits && !collection.fits(row as Record<string, unknown>)) {
        ctx.addIssue({ code: "custom", message: "the fields do not fit together" });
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

/**
 * The words of a push result's `updatedAt` (task 241 round 2), the contract
 * for the phone, also in memory/architecture.md (task 241 entry).
 */
const STORED_TIME_DESCRIPTION =
  "The updatedAt the server holds for this row after the push, Unix ms: when applied, the time stored, which is the time sent held to the server's clock (earlier than the time sent when the phone's clock is ahead); when stale, the stored row's time. Left out for limit_reached. Keep it as the time the server is known to hold (not the time sent), and give the row that time too when it has not changed since it was sent, so the next pull's copy is not taken for an older one";

const PushResultSchema = z
  .object({
    id: z.string().openapi({ description: "The row's id, lower case" }),
    outcome: z.enum(["applied", "stale", "limit_reached"]).openapi({ description: OUTCOME_DESCRIPTION }),
    updatedAt: z.number().int().optional().openapi({ description: STORED_TIME_DESCRIPTION }),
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

/**
 * The words of `resetReason` (task 241), the contract for the phone, also
 * written in memory/architecture.md (task 241 entry).
 */
const RESET_REASON_DESCRIPTION =
  "Why the cursor cannot be continued; null when reset is false. tombstones_dropped: deletions this phone has not seen were dropped (it has been away longer than they are kept, 90 days, or past the limit on kept deletions); pull from \"0\" to the end, then remove every synced row of this collection the full pull did not return. restored: the server's data is not the data this cursor came from (the database was restored to an earlier point); pull from \"0\" to the end, remove NOTHING because it is missing, and upload again every row this phone holds as synced that the full pull did not return. Remove rows by absence only after a full pull started by a tombstones_dropped reset that answered this phone's STORED cursor (the one kept at the end of its last completed pull) and whose every page showed the epoch of that reset answer; a reset that answers a page cursor of a full pull already under way only restarts that pull and never gives that licence (a restored one also cancels a licence held); treat any other value, or a null on a reset, as restored";

const EPOCH_DESCRIPTION =
  "The server's sync epoch, an opaque string compared only for equality. It changes only when the server's database was restored to an earlier point (and the operator ran the restore runbook)";

function pullAnswerSchema(collection: Collection) {
  return z
    .object({
      rows: z.array(pullRowSchema(collection)).openapi({ description: `Rows changed after the cursor, in the server's order of writes: at most limit rows and, past the first row, at most ${MAX_PULL_PAGE_BYTES} bytes of row JSON` }),
      cursor: z.string().openapi({
        description: "Send this as cursor next time, exactly as given (an opaque string). Unchanged when nothing has changed. \"0\" only on a reset; every other answer, an empty collection's too, carries the epoch it was given under",
        example: "42.0.1795900000000",
      }),
      more: z.boolean().openapi({ description: `True when there may be more rows after this page (it holds limit rows, or it stopped early at the page's byte budget of ${MAX_PULL_PAGE_BYTES} bytes of rows): ask again at once with the new cursor` }),
      reset: z.boolean().openapi({
        description:
          "True when the cursor cannot be continued (see resetReason): no rows, cursor \"0\"; pull again from \"0\" to the end. A full pull from \"0\" that no tombstones_dropped reset started (the first one, or one the phone starts on its own) removes nothing by absence",
      }),
      resetReason: z.string().nullable().openapi({ description: RESET_REASON_DESCRIPTION }),
      epoch: z.string().openapi({ description: EPOCH_DESCRIPTION, example: "1795900000000" }),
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
    const given = query.cursor ?? START_CURSOR;
    const parsed = parseCursor(given);
    const limit = Number(query.limit ?? String(DEFAULT_PULL_ROWS));
    if (!parsed || !Number.isInteger(limit) || limit < 1 || limit > MAX_PULL_ROWS) return c.json(INVALID_REQUEST, 400);
    // Only "0" itself is the start; "0.0.<epoch>" (an empty collection pulled before) is checked.
    const cursor = given === START_CURSOR ? ("start" as const) : parsed;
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
    const epoch = formatEpoch(page.epoch);
    if (kept < rows.length) {
      const last = page.rows[kept - 1]!;
      return c.json({ rows: rows.slice(0, kept), cursor: formatCursor({ ...page.cursor, revision: last.revision }), more: true, reset: false, resetReason: null, epoch } as never, 200);
    }
    // A reset answers "0" (the phone starts again); every other cursor carries the epoch.
    const cursorText = page.reset ? START_CURSOR : formatCursor(page.cursor);
    return c.json({ rows, cursor: cursorText, more: page.more, reset: page.reset, resetReason: page.resetReason, epoch } as never, 200);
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
  // UTF-16 units: `text` checks `.length` besides Zod's code-point `.max`.
  aiInterests: text(0, INTERESTS_MAX_UTF16).openapi({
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
  .object({
    ...settingsShape,
    epoch: z.string().openapi({
      description: `${EPOCH_DESCRIPTION}. Settings have no cursor: when it differs from the epoch this phone kept from its last settings pull, the server may have lost changes, so push every setting this phone holds as synced again (each with its own updatedAt) instead of taking older values from this answer`,
      example: "1795900000000",
    }),
    unreadable: z
      .array(z.string())
      .optional()
      .openapi({
        description:
          "Settings the server holds but cannot read now (today only aiInterests: the server's key for it is missing or changed); left out of this answer. Not \"never synced\": keep this phone's own value as it is, and do not push it just because of this. A push that carries one of them may answer 503 sync_unavailable",
      }),
  })
  .openapi("SyncSettings", {
    description: "Every synced setting the account has stored, plus epoch (and unreadable when needed); a setting left out and not listed in unreadable has never been synced (use the phone's own)",
  });

const SettingsPushAnswerSchema = z
  .object({
    results: z.array(
      z
        .object({
          key: z.enum(SYNCED_SETTING_KEYS).openapi({ description: "The setting" }),
          outcome: z.enum(["applied", "stale"]).openapi({ description: "applied: stored. stale: the server holds a change as new or newer; pull to get it" }),
          updatedAt: z
            .number()
            .int()
            .optional()
            .openapi({
              description:
                "The updatedAt the server holds for this setting after the push, Unix ms: when applied, the time stored (the time sent held to the server's clock); when stale, the stored one. Keep it as the time the server is known to hold, and give the setting that time too when it has not changed since it was sent",
            }),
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
      ...commonResponses(""),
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
    const out: Record<string, unknown> = {};
    const unreadable: SyncedSettingKey[] = [];
    for (const entry of stored.settings) {
      let value = entry.value;
      if (entry.key === ENCRYPTED_SETTING) {
        // Stored interests that cannot be read now are left out and named in
        // `unreadable` (task 241), so the other settings still sync and the
        // phone does not take them for never synced.
        const key = await syncEncryptionKey(c.env);
        if (!key) {
          console.error("sync: SYNC_ENCRYPTION_KEY is not set or not 32 bytes");
          unreadable.push(entry.key);
          continue;
        }
        try {
          value = await decryptSyncSetting(key, userId, ENCRYPTED_SETTING, String(value));
        } catch {
          console.error("sync: stored interests could not be decrypted");
          unreadable.push(entry.key);
          continue;
        }
      }
      // Only values that pass today's rule are answered.
      if (SETTING_VALUES[entry.key].safeParse(value).success) out[entry.key] = { value, updatedAt: entry.updatedAt };
    }
    out.epoch = formatEpoch(stored.epoch);
    if (unreadable.length > 0) out.unreadable = unreadable;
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
