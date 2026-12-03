// The sync store (task 222; plan plans/2026-11-24-account-and-subscription.md
// phase B3). Every statement here names the session's user ID, which the
// caller takes from requireSession, never from the request: a row ID sent by
// one account can only ever reach that account's rows, because every primary
// key is (user_id, id).
//
// THE MERGE RULE
//
// - Last writer wins per row, by the phone's own time of the change
//   (`updatedAt`, Unix ms). A push applies a row only when its time is later
//   than the stored row's; on an equal time a deletion beats a live row and
//   anything else keeps what is stored. The comparison is inside the upsert
//   (`ON CONFLICT ... DO UPDATE ... WHERE`), so two pushes racing cannot both
//   win against a third.
// - Clocks: a phone's time is held to the server's clock (`min(updatedAt,
//   now)`), so a phone whose clock runs ahead cannot pin a row against every
//   later change. A phone whose clock runs behind can lose to an older change
//   from another phone; that is the price of letting changes made offline
//   keep their own time. The server's answer is final: a phone replaces its
//   copy with what it pulls unless it holds a change it has not pushed yet.
// - Settings merge the same way, one setting at a time (each key has its own
//   time), so two phones changing different settings both keep their change.
// - A deletion is a tombstone: `deleted_at` (the phone's time, held to the
//   server's) and every content column null, the calendar link's ciphertext
//   included, so a deleted credential is gone from D1 at once. A deletion of
//   a row the server has never seen is stored too (a starter row the person
//   removed before signing in, uploaded later, must stay removed).
// - Pulls never page by `updatedAt` (a change made offline arrives late with
//   an early time and would be skipped). Each write takes the next value of
//   the account's own counter, `sync_state.revision`, in the same D1 batch
//   (one transaction, and D1 runs one at a time), so revisions follow commit
//   order; a phone keeps, per table, the highest revision it has pulled.
//
// BOUNDS
//
// - Live rows per account: calendar links 10, sites 50 (the phone's own
//   limits), list items 500, saved items 1000, listen links 20 (task 249).
//   Checked inside each insert, so no race passes them; a row over the limit is refused on its own
//   (`limit_reached`), the rest of the push is applied. Changing or deleting
//   a row at the limit is always allowed.
// - Tombstones per account and table: at most the table's live limit, and
//   none older than 90 days (server time of the write). Past that the oldest
//   are dropped in the same batch as each push, and the table's floor in
//   `sync_state` rises to the highest revision dropped. A phone's cursor
//   carries the floor it was given; when the floor has risen past the
//   phone's revision since (it has been away longer than the tombstones
//   last), the phone is told `reset` with the reason `tombstones_dropped` and
//   pulls the table again from "0"; only after such a full pull does it
//   remove the synced rows the pull did not return (task 241).
//
// RESTORES (task 241)
//
// - A restore of the database to an earlier point (D1 Time Travel) rolls
//   everything back, this file's counters included, so a phone cannot tell
//   from rows alone whether a row it misses was deleted long ago or lost.
//   The one sync epoch (`sync_epoch`, src/db/schema.ts) is carried in every
//   cursor; the restore runbook (memory/notes/sync-restore-runbook.md) sets
//   it to a value no cursor holds (api/scripts/sync-epoch-bump.sql). A cursor
//   of another epoch, one ahead of the account's counter, or one whose floor
//   is above the table's (floors only rise) is told `reset` with the reason
//   `restored`: the phone pulls again from "0", removes nothing and uploads
//   what the server lacks.
// - At most 100 rows per push (and the 64 KB body cap in app.ts), at most 200
//   rows and MAX_PULL_PAGE_BYTES of row JSON per pull page (the route cuts a
//   page at the budget). Field sizes are checked by the route (src/routes/
//   sync.ts).
// - One push is one D1 batch: one query against D1's per-invocation limit
//   whatever its length (Cloudflare's D1 limits page: "a db.batch() call
//   counts as a single query against it, not one query per statement"), and
//   one transaction, so a push is stored whole or not at all.
//
// D1 errors are rethrown as a fixed SyncStoreError with no cause: Drizzle's and
// D1's messages carry the statement's values, and a calendar link's
// ciphertext or a user ID must never reach a log line.

/** A synced list table. */
export type SyncTableName = "calendarLinks" | "sites" | "savedItems" | "listItems" | "listenLinks";

type TableSpec = {
  /** The D1 table. */
  table: string;
  /** Its floor column in sync_state. */
  floor: string;
  /** The live-row limit per account; also the tombstone limit. */
  cap: number;
  /** Content columns, in order. */
  columns: readonly string[];
};

export const SYNC_TABLES: Readonly<Record<SyncTableName, TableSpec>> = Object.freeze({
  calendarLinks: { table: "sync_calendar_links", floor: "calendar_links_floor", cap: 10, columns: ["name", "url_ciphertext", "created_at"] },
  sites: { table: "sync_sites", floor: "sites_floor", cap: 50, columns: ["url", "title", "category", "mode", "feed_url", "created_at"] },
  savedItems: {
    table: "sync_saved_items",
    floor: "saved_items_floor",
    cap: 1000,
    columns: ["link", "title", "source", "published", "date_source", "excerpt", "category", "notes", "saved_at", "origin", "interest"],
  },
  listItems: { table: "sync_list_items", floor: "list_items_floor", cap: 500, columns: ["kind", "title", "is_done", "created_at"] },
  // Task 249: YouTube channels and playlists and podcast feeds (plans/2026-11-30-listen.md).
  listenLinks: { table: "sync_listen_links", floor: "listen_links_floor", cap: 20, columns: ["kind", "canonical", "opens_in", "name", "created_at"] },
});

/** How long a tombstone is kept (server time of the write). */
export const TOMBSTONE_MAX_AGE_MS = 90 * 24 * 60 * 60 * 1000;
/** The most rows one push may carry. */
export const MAX_PUSH_ROWS = 100;
/** The most rows one pull page returns, and its default. */
export const MAX_PULL_ROWS = 200;
export const DEFAULT_PULL_ROWS = 100;
/**
 * The most bytes of row JSON one pull page carries (task 233): a page stops
 * before the row that would pass it, and always carries at least one row (a
 * single row is at most about 34 KB of JSON: a saved item at every field's
 * cap, see src/routes/sync.ts; about 26 KB before task 264 raised the
 * excerpt to 4000 units).
 */
export const MAX_PULL_PAGE_BYTES = 512 * 1024;
/** Row IDs per in-batch lookup statement: with the user ID, 91 bound parameters (D1 allows 100 per statement). */
const ID_LOOKUP_CHUNK = 90;

export class SyncStoreError extends Error {
  constructor() {
    super("sync-store: storage failed");
    this.name = "SyncStoreError";
  }
}

type SqlValue = string | number | null;

/** One row of a push, already checked and turned into column values by the route. */
export type PushRow = {
  /** Lower-case UUID. */
  id: string;
  /** The phone's time, already held to the server's clock. */
  updatedAt: number;
  deleted: boolean;
  /** Content column values (column name to value); ignored for a deletion. */
  values: Readonly<Record<string, SqlValue>>;
};

/** applied: written. stale: the stored row is as new or newer. limit_reached: a new live row past the table's limit. */
export type PushOutcome = "applied" | "stale" | "limit_reached";

/**
 * What a push did with one row, and the `updatedAt` the server holds for it
 * after the push (task 241 round 2): the time stored when `applied` (the
 * phone's time held to the server's clock, so it can be earlier than the
 * time sent), the stored row's time when `stale`; none for `limit_reached`
 * (nothing of this phone's was stored). A phone keeps it as the time the
 * server is known to hold, never its own time sent.
 */
export type PushResult = { id: string; outcome: PushOutcome; updatedAt?: number };

/** A stored row as the route reads it: the content columns are null on a tombstone. */
export type StoredRow = { id: string; updatedAt: number; deletedAt: number | null; revision: number; values: Record<string, SqlValue> };

/** The phone's time held to the server's clock. */
export const heldToServerClock = (updatedAt: number, now: number) => Math.min(updatedAt, now);

/**
 * Applies `rows` for `userId` (the session's user ID) in one D1 batch and
 * says, per row, what happened. Never throws anything but SyncStoreError.
 */
export async function pushRows(d1: D1Database, name: SyncTableName, userId: string, rows: readonly PushRow[], now: number): Promise<PushResult[]> {
  const spec = SYNC_TABLES[name];
  const { table, columns, cap } = spec;
  const contentList = columns.join(", ");
  const contentParams = columns.map((_, i) => `?${7 + i}`).join(", ");
  const contentSet = columns.map((column) => `${column} = excluded.${column}`).join(", ");
  // ?1 user, ?2 id, ?3 updated_at, ?4 deleted_at, ?5 changed_at, ?6 1 for a deletion, ?7... content.
  const upsert = d1.prepare(
    `INSERT INTO ${table} (user_id, id, updated_at, deleted_at, revision, changed_at, ${contentList}) ` +
      `SELECT ?1, ?2, ?3, ?4, (SELECT revision FROM sync_state WHERE user_id = ?1), ?5, ${contentParams} ` +
      `WHERE ?6 = 1 OR EXISTS (SELECT 1 FROM ${table} WHERE user_id = ?1 AND id = ?2 AND deleted_at IS NULL) ` +
      `OR (SELECT count(*) FROM ${table} WHERE user_id = ?1 AND deleted_at IS NULL) < ${cap} ` +
      `ON CONFLICT (user_id, id) DO UPDATE SET updated_at = excluded.updated_at, deleted_at = excluded.deleted_at, revision = excluded.revision, changed_at = excluded.changed_at, ${contentSet} ` +
      `WHERE excluded.updated_at > ${table}.updated_at OR (excluded.updated_at = ${table}.updated_at AND excluded.deleted_at IS NOT NULL AND ${table}.deleted_at IS NULL) ` +
      `RETURNING id`,
  );
  const bump = d1.prepare("UPDATE sync_state SET revision = revision + 1 WHERE user_id = ?1");
  // Tombstones past the table's limit (newest kept) or older than the window.
  const doomed = `user_id = ?1 AND deleted_at IS NOT NULL AND (changed_at < ?2 OR id NOT IN (SELECT id FROM ${table} WHERE user_id = ?1 AND deleted_at IS NOT NULL ORDER BY revision DESC LIMIT ${cap}))`;
  const cutoff = now - TOMBSTONE_MAX_AGE_MS;

  const statements: D1PreparedStatement[] = [d1.prepare("INSERT INTO sync_state (user_id) VALUES (?1) ON CONFLICT (user_id) DO NOTHING").bind(userId)];
  for (const row of rows) {
    const values = columns.map((column) => (row.deleted ? null : (row.values[column] ?? null)));
    statements.push(bump.bind(userId));
    statements.push(upsert.bind(userId, row.id, row.updatedAt, row.deleted ? row.updatedAt : null, now, row.deleted ? 1 : 0, ...values));
  }
  // The stored rows as the upserts left them, read inside the batch BEFORE the
  // purge (task 233): a row that lost to a tombstone this same batch then
  // drops is still seen, so it is reported stale, not limit_reached. Inside
  // the batch, so there is no read after the commit that could fail and leave
  // a written push answered with an error. Chunks keep each statement under
  // D1's 100 bound parameters.
  const lookups: number[] = [];
  for (let start = 0; start < rows.length; start += ID_LOOKUP_CHUNK) {
    const ids = rows.slice(start, start + ID_LOOKUP_CHUNK).map((row) => row.id);
    lookups.push(statements.length);
    statements.push(
      d1.prepare(`SELECT id, updated_at, deleted_at FROM ${table} WHERE user_id = ?1 AND id IN (${ids.map((_, i) => `?${i + 2}`).join(", ")})`).bind(userId, ...ids),
    );
  }
  statements.push(
    d1.prepare(`UPDATE sync_state SET ${spec.floor} = max(${spec.floor}, coalesce((SELECT max(revision) FROM ${table} WHERE ${doomed}), 0)) WHERE user_id = ?1`).bind(userId, cutoff),
  );
  statements.push(d1.prepare(`DELETE FROM ${table} WHERE ${doomed}`).bind(userId, cutoff));

  let results: D1Result[];
  try {
    results = await d1.batch(statements);
  } catch {
    throw new SyncStoreError();
  }
  const applied = new Set<number>();
  rows.forEach((_, i) => {
    // Statement 0 is the state row; each row then has its bump and its upsert.
    const result = results[2 + 2 * i];
    if (result && Array.isArray(result.results) && result.results.length > 0) applied.add(i);
  });

  // What was not applied is stale or over the limit; the in-batch read tells which.
  const stored = new Map<string, { updatedAt: number; deletedAt: number | null }>();
  for (const index of lookups) {
    const found = results[index] as D1Result<{ id: string; updated_at: number; deleted_at: number | null }> | undefined;
    if (!found || !Array.isArray(found.results)) throw new SyncStoreError();
    for (const row of found.results) stored.set(row.id, { updatedAt: row.updated_at, deletedAt: row.deleted_at });
  }
  return rows.map((row, i): PushResult => {
    // The time stored: the row's own, already held to the server's clock.
    if (applied.has(i)) return { id: row.id, outcome: "applied", updatedAt: row.updatedAt };
    const current = stored.get(row.id);
    const newer = current !== undefined && (current.updatedAt > row.updatedAt || (current.updatedAt === row.updatedAt && !(row.deleted && current.deletedAt === null)));
    if (row.deleted || newer) return current === undefined ? { id: row.id, outcome: "stale" } : { id: row.id, outcome: "stale", updatedAt: current.updatedAt };
    return { id: row.id, outcome: "limit_reached" };
  });
}

/**
 * Where a phone is in one table: the highest revision it has pulled, the
 * table's floor when it pulled it, and the sync epoch it pulled under (task
 * 241). Sent and answered as one opaque string, `<revision>.<floor>.<epoch>`;
 * "0" alone is the start. Cursors given before task 241 (`<revision>.<floor>`,
 * or a bare revision) are read with epoch 0, the epoch of a database whose
 * runbook step has never run, so they carry on until a restore.
 */
export type PullCursor = { revision: number; floor: number; epoch: number };

/** The start of a full pull: no position, nothing to check. */
export const START_CURSOR = "0";

// Each part a whole number of at most 16 digits with no leading zero, at most
// three parts; anything else is not a cursor (400). An epoch is a time in
// Unix ms (13 digits until the year 2286).
const CURSOR_PATTERN = /^(0|[1-9]\d{0,15})(?:\.(0|[1-9]\d{0,15})(?:\.(0|[1-9]\d{0,15}))?)?$/;

/** The cursor in a request, or null when it is not one. A bare revision means floor 0; two parts mean epoch 0. */
export function parseCursor(text: string): PullCursor | null {
  if (text.length > 50) return null;
  const match = CURSOR_PATTERN.exec(text);
  if (!match) return null;
  const revision = Number(match[1]);
  const floor = Number(match[2] ?? "0");
  const epoch = Number(match[3] ?? "0");
  return Number.isSafeInteger(revision) && Number.isSafeInteger(floor) && Number.isSafeInteger(epoch) ? { revision, floor, epoch } : null;
}

/**
 * Always the three parts, also for an empty table ("0.0.<epoch>", never "0"):
 * a phone's next pull then names the epoch it pulled under and is checked,
 * so a restore that lands between its pull and its push is noticed.
 */
export const formatCursor = (cursor: PullCursor) => `${cursor.revision}.${cursor.floor}.${cursor.epoch}`;

/** The epoch as the API shows it: an opaque string, compared only for equality. */
export const formatEpoch = (epoch: number) => String(epoch);

/**
 * Why a cursor cannot be continued (task 241):
 * - `tombstones_dropped`: deletions this phone has not seen were dropped
 *   (90 days, or past the table's cap) since its cursor was given. After a
 *   full pull from "0" the phone removes the synced rows it did not get.
 * - `restored`: the server's data is not the data the cursor came from (the
 *   runbook changed the epoch after a restore, or the account's counter or
 *   the table's floor is below what the cursor says, which only a restore
 *   does). The phone removes nothing and uploads what the server lacks.
 */
export type ResetReason = "tombstones_dropped" | "restored";

export type PullPage = { reset: boolean; resetReason: ResetReason | null; rows: StoredRow[]; cursor: PullCursor; more: boolean; epoch: number };

/** The current sync epoch: 0 when the runbook's statement has never run. */
const EPOCH_QUERY = "SELECT epoch FROM sync_epoch WHERE id = 1";

/**
 * Decides whether `cursor` (not the start) can be continued against the
 * account's `revision`, the table's `floor` and the database's `epoch`.
 * `restored` wins over `tombstones_dropped`.
 */
export function resetReasonFor(cursor: PullCursor, state: { revision: number; floor: number; epoch: number }): ResetReason | null {
  if (cursor.epoch !== state.epoch || cursor.revision > state.revision || cursor.floor > state.floor) return "restored";
  // The floor has risen since the cursor was given and passed its revision.
  // A cursor below an unchanged floor is fine: it comes from a pull that
  // started at "0" after those tombstones were dropped (its pages sit below
  // the floor whenever the newest rows are older than the dropped
  // tombstones), and such a pull already holds everything that is left.
  if (cursor.floor < state.floor && cursor.revision < state.floor) return "tombstones_dropped";
  return null;
}

/**
 * One page of `userId`'s rows changed after `cursor`, oldest first. `start`
 * is a pull from "0": nothing to check, never a reset.
 *
 * `reset` when the cursor cannot be continued (see `resetReasonFor`): no
 * rows, cursor "0", a reason, and the phone pulls the table again from "0".
 * Never throws anything but SyncStoreError.
 */
export async function pullRows(d1: D1Database, name: SyncTableName, userId: string, cursor: PullCursor | "start", limit: number): Promise<PullPage> {
  const spec = SYNC_TABLES[name];
  const from = cursor === "start" ? 0 : cursor.revision;
  let state: D1Result<{ revision: number; floor: number }>;
  let epochRow: D1Result<{ epoch: number }>;
  let found: D1Result<Record<string, SqlValue>>;
  try {
    // One batch, so the epoch, the state and the rows are read at one moment.
    [epochRow, state, found] = (await d1.batch([
      d1.prepare(EPOCH_QUERY),
      d1.prepare(`SELECT revision, ${spec.floor} AS floor FROM sync_state WHERE user_id = ?1`).bind(userId),
      d1
        .prepare(`SELECT id, updated_at, deleted_at, revision, ${spec.columns.join(", ")} FROM ${spec.table} WHERE user_id = ?1 AND revision > ?2 ORDER BY revision LIMIT ?3`)
        .bind(userId, from, limit),
    ])) as [D1Result<{ epoch: number }>, D1Result<{ revision: number; floor: number }>, D1Result<Record<string, SqlValue>>];
  } catch {
    throw new SyncStoreError();
  }
  const epoch = readEpoch(epochRow);
  const current = state.results[0];
  const revision = current?.revision ?? 0;
  const floor = current?.floor ?? 0;
  if (cursor !== "start") {
    const reason = resetReasonFor(cursor, { revision, floor, epoch });
    if (reason) return { reset: true, resetReason: reason, rows: [], cursor: { revision: 0, floor: 0, epoch }, more: false, epoch };
  }
  const rows: StoredRow[] = found.results.map((row) => ({
    id: String(row.id),
    updatedAt: Number(row.updated_at),
    deletedAt: row.deleted_at === null ? null : Number(row.deleted_at),
    revision: Number(row.revision),
    values: Object.fromEntries(spec.columns.map((column) => [column, row[column] ?? null])),
  }));
  const last = rows.at(-1);
  return { reset: false, resetReason: null, rows, cursor: { revision: last ? last.revision : from, floor, epoch }, more: rows.length === limit, epoch };
}

/** The epoch in a read of `EPOCH_QUERY`; a value that is not a safe whole number fails the read. */
function readEpoch(result: D1Result<{ epoch: number }>): number {
  const row = result.results[0];
  if (row === undefined) return 0;
  const epoch = Number(row.epoch);
  if (!Number.isSafeInteger(epoch) || epoch < 0) throw new SyncStoreError();
  return epoch;
}

// ───────────────────────── settings ─────────────────────────

/**
 * The settings that sync, by key. Anything else on the phone stays on the
 * phone (see src/routes/sync.ts). The AI mode and the interests text sync
 * since task 244 (the user's decision of 2026-11-30); they are data only:
 * nothing in the API reads them to decide or start an AI search. The route
 * encrypts the interests before they reach this store, so `value` holds
 * their ciphertext (a JSON string), never the text. Adding a key is an entry
 * here and a value rule in the route.
 */
export const SYNCED_SETTING_KEYS = ["zip", "hudHue", "hudLightness", "aiMode", "aiInterests"] as const;
export type SyncedSettingKey = (typeof SYNCED_SETTING_KEYS)[number];

export type SettingWrite = { key: SyncedSettingKey; value: unknown; updatedAt: number };

/**
 * What a settings push did with one setting, and the `updatedAt` the server
 * holds for it after the push (task 241 round 2): the time stored when
 * `applied` (held to the server's clock), the stored one when `stale`.
 */
export type SettingResult = { key: SyncedSettingKey; outcome: "applied" | "stale"; updatedAt?: number };

/** Applies each setting by its own time, in one batch. Never throws anything but SyncStoreError. */
export async function pushSettings(d1: D1Database, userId: string, writes: readonly SettingWrite[], now: number): Promise<SettingResult[]> {
  const upsert = d1.prepare(
    "INSERT INTO sync_settings (user_id, key, value, updated_at, changed_at) VALUES (?1, ?2, ?3, ?4, ?5) " +
      "ON CONFLICT (user_id, key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at, changed_at = excluded.changed_at " +
      "WHERE excluded.updated_at > sync_settings.updated_at RETURNING key",
  );
  let results: D1Result[];
  try {
    // The stored times read inside the same batch, after the upserts (task
    // 241 round 2): a stale setting is answered with the time the server holds.
    results = await d1.batch([
      ...writes.map((write) => upsert.bind(userId, write.key, JSON.stringify(write.value ?? null), write.updatedAt, now)),
      d1.prepare("SELECT key, updated_at FROM sync_settings WHERE user_id = ?1").bind(userId),
    ]);
  } catch {
    throw new SyncStoreError();
  }
  const found = results[writes.length] as D1Result<{ key: string; updated_at: number }> | undefined;
  if (!found || !Array.isArray(found.results)) throw new SyncStoreError();
  const stored = new Map(found.results.map((row) => [row.key, Number(row.updated_at)]));
  return writes.map((write, i): SettingResult => {
    if ((results[i]?.results?.length ?? 0) > 0) return { key: write.key, outcome: "applied", updatedAt: write.updatedAt };
    const current = stored.get(write.key);
    return current === undefined ? { key: write.key, outcome: "stale" } : { key: write.key, outcome: "stale", updatedAt: current };
  });
}

/**
 * Every synced setting `userId` has, with its time, and the sync epoch read
 * at the same moment (task 241: settings have no cursor, so the epoch is
 * answered on its own). Keys this build does not know are left out.
 */
export async function pullSettings(d1: D1Database, userId: string): Promise<{ settings: { key: SyncedSettingKey; value: unknown; updatedAt: number }[]; epoch: number }> {
  let found: D1Result<{ key: string; value: string; updated_at: number }>;
  let epochRow: D1Result<{ epoch: number }>;
  try {
    [epochRow, found] = (await d1.batch([d1.prepare(EPOCH_QUERY), d1.prepare("SELECT key, value, updated_at FROM sync_settings WHERE user_id = ?1").bind(userId)])) as [
      D1Result<{ epoch: number }>,
      D1Result<{ key: string; value: string; updated_at: number }>,
    ];
  } catch {
    throw new SyncStoreError();
  }
  const epoch = readEpoch(epochRow);
  const out: { key: SyncedSettingKey; value: unknown; updatedAt: number }[] = [];
  for (const row of found.results) {
    if (!(SYNCED_SETTING_KEYS as readonly string[]).includes(row.key)) continue;
    let value: unknown;
    try {
      value = JSON.parse(row.value);
    } catch {
      continue;
    }
    out.push({ key: row.key as SyncedSettingKey, value, updatedAt: row.updated_at });
  }
  return { settings: out, epoch };
}
