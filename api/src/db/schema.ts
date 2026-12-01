// Drizzle schema for D1. Generate migrations into ../migrations with
// `npx drizzle-kit generate`; apply them locally with
// `npx wrangler d1 migrations apply seasign --local`.
//
// Nothing here imports `cloudflare:*`, so the spec writer can load it in Node.
import { sql } from "drizzle-orm";
import { index, integer, primaryKey, sqliteTable, text } from "drizzle-orm/sqlite-core";

/**
 * One Google Calendar push channel (task 156, plan
 * plans/2026-11-19-google-calendar-push.md). Google calls the webhook with the
 * channel id and token; the row says which phone to wake. It holds no Google
 * token, no calendar id, no user id and no event data: a leaked row says only
 * "this phone watches some calendar until then".
 */
export const calendarChannels = sqliteTable(
  "calendar_channels",
  {
    /** Our random channel id, sent to Google as the channel's `id` and back to us in X-Goog-Channel-ID. */
    id: text("id").primaryKey(),
    /** Lowercase hex SHA-256 of the channel token (X-Goog-Channel-Token). The token itself is not kept. */
    tokenHash: text("token_hash").notNull(),
    /** Google's resourceId from the watch answer; channels.stop needs it. */
    resourceId: text("resource_id").notNull(),
    /** The APNs device token, lowercase hex. */
    deviceToken: text("device_token").notNull(),
    /** Which APNs host the device token belongs to. */
    environment: text("environment", { enum: ["sandbox", "production"] }).notNull(),
    /** When Google stops the channel, Unix milliseconds. */
    expiresAt: integer("expires_at").notNull(),
    /** When the row was written, Unix milliseconds. */
    createdAt: integer("created_at").notNull(),
  },
  (table) => [index("calendar_channels_device_token").on(table.deviceToken), index("calendar_channels_expires_at").on(table.expiresAt)],
);

export type CalendarChannel = typeof calendarChannels.$inferSelect;

// ───────────────────────── Better Auth (task 13) ─────────────────────────
//
// The four tables Better Auth's Drizzle adapter uses, as `npx auth@1.7.28
// generate --adapter drizzle --dialect sqlite` wrote them for the options in
// src/auth.ts (Apple provider and the bearer plugin add no columns). The
// generator's relations are left out: joins are not turned on. Regenerate
// when a Better Auth upgrade or a new plugin changes the schema, and keep the
// table and column names: the adapter maps by them. `user.apple_email` was
// added by hand after generation and is not part of Better Auth's schema.
//
// What is kept, and what is not (src/auth.ts makes it so):
// - user: an account is Apple's `sub` and nothing else. Better Auth's
//   `email` column (NOT NULL, UNIQUE, and what Better Auth would link
//   accounts by) holds `<sub>@apple.seasign.invalid`, made from the sub, never
//   a real address; `email_verified` is false. The real address Apple sent is
//   in our own `apple_email` column (task 13 rework, migration 0002). Name is
//   empty unless Apple sent one.
// - account: provider "apple" and Apple's stable `sub` as account_id. The
//   identity token, access and refresh token columns stay empty.
// - session: the session token, expiry and the client's user agent. No IP
//   address is recorded.
// - verification: holds only the marks of used Apple identity tokens (id `apple-id-token-used:<SHA-256>`, 65 minutes; task 226, src/routes/auth.ts).

export const user = sqliteTable("user", {
  id: text("id").primaryKey(),
  name: text("name").notNull(),
  email: text("email").notNull().unique(),
  emailVerified: integer("email_verified", { mode: "boolean" })
    .default(false)
    .notNull(),
  image: text("image"),
  createdAt: integer("created_at", { mode: "timestamp_ms" })
    .default(sql`(cast(unixepoch('subsecond') * 1000 as integer))`)
    .notNull(),
  updatedAt: integer("updated_at", { mode: "timestamp_ms" })
    .default(sql`(cast(unixepoch('subsecond') * 1000 as integer))`)
    .$onUpdate(() => /* @__PURE__ */ new Date())
    .notNull(),
  /**
   * Ours, not Better Auth's (Better Auth does not know this column): the
   * email from the first verified Apple identity token that carried one,
   * lower-cased, a real or private relay address. Not unique: two Apple
   * accounts may share an address and are still two users. Written by
   * recordAppleEmail in src/auth.ts, never by anything the client sends.
   */
  appleEmail: text("apple_email"),
});

export const session = sqliteTable(
  "session",
  {
    id: text("id").primaryKey(),
    expiresAt: integer("expires_at", { mode: "timestamp_ms" }).notNull(),
    token: text("token").notNull().unique(),
    createdAt: integer("created_at", { mode: "timestamp_ms" })
      .default(sql`(cast(unixepoch('subsecond') * 1000 as integer))`)
      .notNull(),
    updatedAt: integer("updated_at", { mode: "timestamp_ms" })
      .$onUpdate(() => /* @__PURE__ */ new Date())
      .notNull(),
    ipAddress: text("ip_address"),
    userAgent: text("user_agent"),
    userId: text("user_id")
      .notNull()
      .references(() => user.id, { onDelete: "cascade" }),
  },
  (table) => [index("session_userId_idx").on(table.userId)],
);

export const account = sqliteTable(
  "account",
  {
    id: text("id").primaryKey(),
    accountId: text("account_id").notNull(),
    providerId: text("provider_id").notNull(),
    userId: text("user_id")
      .notNull()
      .references(() => user.id, { onDelete: "cascade" }),
    accessToken: text("access_token"),
    refreshToken: text("refresh_token"),
    idToken: text("id_token"),
    accessTokenExpiresAt: integer("access_token_expires_at", {
      mode: "timestamp_ms",
    }),
    refreshTokenExpiresAt: integer("refresh_token_expires_at", {
      mode: "timestamp_ms",
    }),
    scope: text("scope"),
    password: text("password"),
    createdAt: integer("created_at", { mode: "timestamp_ms" })
      .default(sql`(cast(unixepoch('subsecond') * 1000 as integer))`)
      .notNull(),
    updatedAt: integer("updated_at", { mode: "timestamp_ms" })
      .$onUpdate(() => /* @__PURE__ */ new Date())
      .notNull(),
  },
  (table) => [index("account_userId_idx").on(table.userId)],
);

export const verification = sqliteTable(
  "verification",
  {
    id: text("id").primaryKey(),
    identifier: text("identifier").notNull(),
    value: text("value").notNull(),
    expiresAt: integer("expires_at", { mode: "timestamp_ms" }).notNull(),
    createdAt: integer("created_at", { mode: "timestamp_ms" })
      .default(sql`(cast(unixepoch('subsecond') * 1000 as integer))`)
      .notNull(),
    updatedAt: integer("updated_at", { mode: "timestamp_ms" })
      .default(sql`(cast(unixepoch('subsecond') * 1000 as integer))`)
      .$onUpdate(() => /* @__PURE__ */ new Date())
      .notNull(),
  },
  (table) => [index("verification_identifier_idx").on(table.identifier)],
);

export type User = typeof user.$inferSelect;
export type Session = typeof session.$inferSelect;

// ───────────────────────── Entitlements (task 221) ─────────────────────────

/**
 * One row per Apple auto-renewable subscription tied to an account (plan
 * plans/2026-11-24-account-and-subscription.md, phase B2). Written only by
 * `recordVerifiedSubscription` in src/lib/entitlements.ts, from facts that
 * Apple's App Store Server API answered (the link route, task 227); never from
 * anything the phone sends directly. Read only by `activeEntitlement`,
 * scoped by the session's user ID.
 *
 * Only what the check and later notification handling need is kept: no
 * price, currency, storefront, offer, auto-renew or app account token.
 * Times are Unix milliseconds, as Apple gives them.
 *
 * No longer written or read since task 256 (plans/2026-12-01-free-app-own-
 * ai-key.md: the app is free; src/lib/entitlements.ts, appstore.ts and
 * apple-recheck.ts and the link and notification routes were deleted). The
 * table stays so that no migration drops anything; account deletion still
 * deletes any rows an account has. The comments below describe what the
 * columns meant.
 */
export const entitlements = sqliteTable(
  "entitlements",
  {
    /**
     * Apple's `originalTransactionId`: the same for every renewal of one
     * subscription, and what App Store Server Notifications and the App Store
     * Server API name a subscription by. The primary key, so one Apple
     * subscription can belong to one account only.
     */
    originalTransactionId: text("original_transaction_id").primaryKey(),
    /** The account it belongs to. Deleting the user deletes its entitlements. Not unique: a user who rebuys under another Apple ID has a second row. */
    userId: text("user_id")
      .notNull()
      .references(() => user.id, { onDelete: "cascade" }),
    /** Apple's `productId`: technology.artisan.seasign.monthly (base tier) or technology.artisan.seasign.ai.monthly (AI tier, task 227). The tier is read from it; any other value is never active. */
    productId: text("product_id").notNull(),
    /**
     * Apple's `environment`, "Sandbox" or "Production", in Apple's casing.
     * The check ignores it: a sandbox subscription counts the same as a real
     * one (the user's decision of 2026-11-27; App Review buys in the sandbox
     * against the production server). Kept so the two can be told apart and
     * so a re-check asks the right App Store Server API host.
     */
    environment: text("environment").notNull(),
    /**
     * Our own word for the subscription's state: "active", "expired",
     * "billing_retry", "grace_period" or "revoked" (Apple's status 1 to 5).
     * Plain text on purpose: only "active" counts, and any other value,
     * including one a later build writes and this one does not know, is not
     * active.
     */
    state: text("state").notNull(),
    /** Apple's `expiresDate`: when this period ends. Null when Apple gave none, which is never active. */
    expiresAt: integer("expires_at"),
    /** Apple's `revocationDate` (refund or revocation). Any value at all means not active. */
    revokedAt: integer("revoked_at"),
    /**
     * Apple's `signedDate` of the data last applied. Notifications are
     * retried and can arrive out of order; facts signed at or before this are
     * ignored, so a late "active" cannot undo a revocation.
     */
    signedAt: integer("signed_at").notNull(),
    /** When this server last wrote the row (the injected clock). */
    updatedAt: integer("updated_at").notNull(),
    /**
     * When Apple last answered about this subscription (task 228): set on
     * every answer from the App Store Server API that names the row and is
     * recorded or agrees with it, also when the answer changes nothing
     * (`updated_at` does not move then). Also set when Apple answers
     * explicitly that it does not know the row's transaction ID, but only on
     * a row that already grants nothing (task 233, `markNotKnownToApple` in
     * src/lib/apple-recheck.ts; such a stamp is asked about again after 24
     * hours). Null means never confirmed, which counts as due for a re-check.
     * The hourly re-check before AI search reads it; it never grants anything
     * itself.
     */
    confirmedAt: integer("confirmed_at"),
  },
  (table) => [index("entitlements_user_id").on(table.userId)],
);

export type Entitlement = typeof entitlements.$inferSelect;

// ───────────────────────── AI searches (task 224) ─────────────────────────

/**
 * One AI search per account per UTC day (plan plans/2026-11-27-two-tiers-and-
 * own-ai-key.md, "The daily limit"). The row is the day's reservation and,
 * once Anthropic has answered, the day's kept result.
 *
 * - The reservation is one `INSERT ... ON CONFLICT DO NOTHING RETURNING` on
 *   the primary key (user_id, day), made before Anthropic is called, so two
 *   requests at once cannot both pass.
 * - Nothing gives it back (task 243, the user's decision of 2026-11-30):
 *   any attempt that reaches Anthropic uses the day, whatever Anthropic
 *   answers, so one account causes at most one call a UTC day. A
 *   "released" row and a `give_backs` above 0 are left over from task
 *   224's give-back, which task 243 removed; such a row counts as used.
 * - `result` holds the items returned that day (which name the person's
 *   interests), so the row is keyed by the session's user ID only, never
 *   logged, and deleted with the account (cascade). A user's days before
 *   yesterday are deleted when a new day is reserved.
 *
 * No longer written or read since task 255 (AI search runs on the person's
 * own key, with no daily limit and nothing kept; the code that used it,
 * src/lib/ai-searches.ts, was deleted). The table stays so that no migration
 * drops anything; DELETE /v1/account still deletes a person's old rows.
 */
export const aiSearches = sqliteTable(
  "ai_searches",
  {
    /** The account (the session's user ID). Deleting the user deletes its rows. */
    userId: text("user_id")
      .notNull()
      .references(() => user.id, { onDelete: "cascade" }),
    /** The UTC day of the search, YYYY-MM-DD, from the server's clock (never the phone's time zone). */
    day: text("day").notNull(),
    /** "reserved" while the search runs and after one that ended without a kept result (failed, timed out, or not stored), "done" once its result is kept. "released" only in rows written before task 243 (a give-back); it counts as used. */
    state: text("state").notNull(),
    /** The kept answer, JSON `{items, searchedAt}`, once state is "done"; null before. */
    result: text("result"),
    /** When the reservation was made, Unix milliseconds. */
    createdAt: integer("created_at").notNull(),
    /** When the row last changed, Unix milliseconds. */
    updatedAt: integer("updated_at").notNull(),
    /** No longer written (task 243 removed the give-back); left in place because dropping a column is not an additive migration. Was: how many times this day's reservation was given back, at most 2. */
    giveBacks: integer("give_backs").notNull().default(0),
  },
  (table) => [primaryKey({ columns: [table.userId, table.day] })],
);

export type AiSearch = typeof aiSearches.$inferSelect;

// ───────────────────────── Sync (task 222) ─────────────────────────
//
// What a person's phones share (plan plans/2026-11-24-account-and-
// subscription.md, phase B3; free since task 256). Every row belongs to one account: the primary
// key always starts with `user_id`, so two accounts may use the same row ID
// (the starter rows do) without ever meeting, and every query names the
// session's user ID. Deleting the user deletes every row (cascade), so
// account deletion (task 223) needs nothing more here.
//
// The merge rule and the bounds are in src/lib/sync-store.ts:
// - `updated_at` is the phone's time of the change (Unix ms), held to the
//   server's clock when it is ahead; the later one wins, a deletion wins a tie.
// - `revision` is the server's own order of writes, one counter per account
//   (`sync_state.revision`); pulls page by it, never by `updated_at`.
// - A deletion is a tombstone: `deleted_at` set and every content column
//   null (the calendar link's ciphertext included). Tombstones are dropped
//   after 90 days or past the per-table cap, oldest first; the table's floor in
//   `sync_state` then rises, and a phone whose cursor is below it is told to
//   pull again from the start, with the reason `tombstones_dropped` (task 241).
// - `sync_epoch` (task 241) is one value for the whole database, carried in
//   every cursor. The operator changes it after restoring the database to an
//   earlier point (memory/notes/sync-restore-runbook.md); a cursor from
//   another epoch is told to pull again with the reason `restored`, and the
//   phone then removes nothing and uploads again.
//
// Written and read only by src/lib/sync-store.ts (and the runbook's
// api/scripts/sync-epoch-bump.sql).

/** One row per account that has ever pushed: the account's revision counter and each table's purge floor. */
export const syncState = sqliteTable("sync_state", {
  userId: text("user_id")
    .primaryKey()
    .references(() => user.id, { onDelete: "cascade" }),
  /** The last revision given to a write of this account. Only ever rises. */
  revision: integer("revision").notNull().default(0),
  /** The highest revision of a tombstone dropped from each table; a cursor below it cannot be continued. */
  calendarLinksFloor: integer("calendar_links_floor").notNull().default(0),
  sitesFloor: integer("sites_floor").notNull().default(0),
  savedItemsFloor: integer("saved_items_floor").notNull().default(0),
  listItemsFloor: integer("list_items_floor").notNull().default(0),
  /** Task 249: listen links (YouTube channels and playlists, podcast feeds). */
  listenLinksFloor: integer("listen_links_floor").notNull().default(0),
});

/**
 * The sync epoch (task 241): at most one row, `id` 1, holding no user data.
 * No row means epoch 0, the value every cursor given before task 241 carries.
 * Never written by the Worker: only the restore runbook's statement
 * (api/scripts/sync-epoch-bump.sql), run after a restore, sets it, to the
 * wall-clock time of that run in Unix ms (or one more than the stored value,
 * if that is later). A restore rolls this row back with everything else, so
 * the runbook's step, not the restore, is what makes phones notice. Global,
 * not per account: a restore is of the whole database, and a per-account
 * value in `sync_state` would come back at its default for an account whose
 * row the restore removed.
 */
export const syncEpoch = sqliteTable("sync_epoch", {
  id: integer("id").primaryKey(),
  epoch: integer("epoch").notNull(),
  /** When the runbook's statement last ran, Unix ms. */
  changedAt: integer("changed_at").notNull(),
});

/** The synced settings, one row per key (src/lib/sync-store.ts lists the keys), each with its own time, so two phones changing different settings both keep their change. */
export const syncSettings = sqliteTable(
  "sync_settings",
  {
    userId: text("user_id")
      .notNull()
      .references(() => user.id, { onDelete: "cascade" }),
    key: text("key").notNull(),
    /** The value as JSON (null = the app's default). */
    value: text("value").notNull(),
    updatedAt: integer("updated_at").notNull(),
    /** Server time of the write. */
    changedAt: integer("changed_at").notNull(),
  },
  (table) => [primaryKey({ columns: [table.userId, table.key] })],
);

/** Columns every synced list table has. */
const syncRowColumns = () => ({
  userId: text("user_id")
    .notNull()
    .references(() => user.id, { onDelete: "cascade" }),
  /** The phone's UUID for the row, lower case. */
  id: text("id").notNull(),
  /** The phone's time of the last change, Unix ms (held to the server's clock). */
  updatedAt: integer("updated_at").notNull(),
  /** Set (the phone's time of the deletion) on a tombstone; every content column is then null. */
  deletedAt: integer("deleted_at"),
  /** The account's revision at this write (server order; pulls page by it). */
  revision: integer("revision").notNull(),
  /** Server time of the write; tombstones are dropped 90 days after it. */
  changedAt: integer("changed_at").notNull(),
});

/**
 * A calendar link is a credential (a Google secret address opens the whole
 * calendar), so only its AES-GCM ciphertext is stored, bound to the account
 * and row (src/lib/sync-crypto.ts). The name is the user's label.
 */
export const syncCalendarLinks = sqliteTable(
  "sync_calendar_links",
  {
    ...syncRowColumns(),
    name: text("name"),
    /** `v1.<base64 of IV and ciphertext>`; never the link itself. */
    urlCiphertext: text("url_ciphertext"),
    createdAt: integer("created_at"),
  },
  (table) => [primaryKey({ columns: [table.userId, table.id] }), index("sync_calendar_links_revision").on(table.userId, table.revision)],
);

/** A followed site. Its ID is the UUIDv5 of `url` (src/lib/sync-ids.ts), so two phones following one page share a row. */
export const syncSites = sqliteTable(
  "sync_sites",
  {
    ...syncRowColumns(),
    url: text("url"),
    title: text("title"),
    category: text("category"),
    mode: text("mode"),
    feedUrl: text("feed_url"),
    createdAt: integer("created_at"),
  },
  (table) => [primaryKey({ columns: [table.userId, table.id] }), index("sync_sites_revision").on(table.userId, table.revision)],
);

/** A saved article with the user's notes. Its ID is the UUIDv5 of `link`, so one article saved on two phones is one row. */
export const syncSavedItems = sqliteTable(
  "sync_saved_items",
  {
    ...syncRowColumns(),
    link: text("link"),
    title: text("title"),
    source: text("source"),
    published: integer("published"),
    dateSource: text("date_source"),
    excerpt: text("excerpt"),
    category: text("category"),
    notes: text("notes"),
    savedAt: integer("saved_at"),
    origin: text("origin"),
    interest: text("interest"),
  },
  (table) => [primaryKey({ columns: [table.userId, table.id] }), index("sync_saved_items_revision").on(table.userId, table.revision)],
);

/** One line of the Do or Get list. */
export const syncListItems = sqliteTable(
  "sync_list_items",
  {
    ...syncRowColumns(),
    kind: text("kind"),
    title: text("title"),
    isDone: integer("is_done", { mode: "boolean" }),
    createdAt: integer("created_at"),
  },
  (table) => [primaryKey({ columns: [table.userId, table.id] }), index("sync_list_items_revision").on(table.userId, table.revision)],
);

/**
 * A listen link (task 249, plans/2026-11-30-listen.md): a YouTube channel, a
 * YouTube playlist or a podcast feed, as POST /v1/listen/resolve answered it.
 * Its ID is the UUIDv5 of `canonical` (src/lib/sync-ids.ts), so one link added
 * on two phones is one row. `opens_in` is where a playlist opens (`youtube` or
 * `youtube_music`), a word rather than a boolean column (pulls give booleans
 * back only for `is_done`).
 */
export const syncListenLinks = sqliteTable(
  "sync_listen_links",
  {
    ...syncRowColumns(),
    kind: text("kind"),
    canonical: text("canonical"),
    opensIn: text("opens_in"),
    name: text("name"),
    createdAt: integer("created_at"),
  },
  (table) => [primaryKey({ columns: [table.userId, table.id] }), index("sync_listen_links_revision").on(table.userId, table.revision)],
);

// ───────────────────────── Account deletion (task 223) ─────────────────────────

/**
 * The one thing kept after an account is deleted, for two days at most: that
 * a subscription's AI search of a UTC day was used (task 223, decision 4 of
 * the lead's note of 2026-11-27). Without it, deleting the account (whose
 * `ai_searches` rows go with it) and linking the same Apple subscription to a
 * new account would give a second search the same day.
 *
 * The row names no person: its ID is an HMAC-SHA-256, keyed from the
 * server's auth secret, of the subscription's original transaction ID and the
 * day (src/lib/ai-use-marks.ts), so the transaction ID cannot be recovered or
 * guessed from it, and nothing else is stored. Written only in the deletion's
 * batch (src/routes/account.ts); read only by POST /v1/discover before it
 * reserves the day; rows past `expires_at` are cleared by each deletion.
 *
 * No longer written or read since task 255 (src/lib/ai-use-marks.ts was
 * deleted with the daily limit), and since task 256 nothing clears it
 * either. The table stays so that no migration drops anything.
 */
export const aiSearchMarks = sqliteTable("ai_search_marks", {
  /** Lowercase hex HMAC-SHA-256 of `<original transaction ID>:<UTC day>`. */
  id: text("id").primaryKey(),
  /** Unix ms: the start of the second UTC day after the marked day; the row means nothing after it. */
  expiresAt: integer("expires_at").notNull(),
});
