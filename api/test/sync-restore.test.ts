import { env } from "cloudflare:workers";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import bumpSql from "../scripts/sync-epoch-bump.sql?raw";
import { account as accountTable, entitlements, session, syncCalendarLinks, syncEpoch, syncListItems, syncListenLinks, syncSavedItems, syncSettings, syncSites, syncState, user, verification } from "../src/db/schema.ts";
import { uuidV5 } from "../src/lib/sync-ids.ts";
import { TOMBSTONE_MAX_AGE_MS, SYNC_TABLES, formatCursor, parseCursor, resetReasonFor } from "../src/lib/sync-store.ts";
import { startWorker } from "./start-worker.ts";
import { DAY, MINUTE, account, call, db, insertRow, setUpWorld, stubOutbound } from "./sync-world.ts";

startWorker();
setUpWorld();

// Task 241: a phone that misses rows after a full pull must be told why, so
// it removes rows by absence only when deletions were really dropped, never
// after the server's database was restored to an earlier point. A restore
// (D1 Time Travel: "overwrites the database in place") is simulated here by
// putting the sync tables, `sync_epoch` included, back as they were; the
// account, its session and its subscription are kept, as they would be by a
// restore to a point after they were made. The runbook's step is the very
// file the operator runs (api/scripts/sync-epoch-bump.sql).

/** Every table a restore of the sync data rolls back, the epoch with them. */
const RESTORED_TABLES = ["sync_state", "sync_settings", "sync_calendar_links", "sync_sites", "sync_saved_items", "sync_list_items", "sync_listen_links", "sync_epoch"] as const;

type Snapshot = Record<string, Record<string, unknown>[]>;

async function snapshot(): Promise<Snapshot> {
  const out: Snapshot = {};
  for (const table of RESTORED_TABLES) out[table] = (await env.DB.prepare(`SELECT * FROM ${table}`).all<Record<string, unknown>>()).results;
  return out;
}

/** Puts every sync table, the epoch included, back as `point` held it (an empty snapshot: a restore to before any sync). */
async function restoreTo(point: Snapshot | "empty"): Promise<void> {
  const statements: D1PreparedStatement[] = [];
  for (const table of RESTORED_TABLES) statements.push(env.DB.prepare(`DELETE FROM ${table}`));
  if (point !== "empty") {
    for (const table of RESTORED_TABLES) {
      for (const row of point[table]!) {
        const columns = Object.keys(row);
        statements.push(env.DB.prepare(`INSERT INTO ${table} (${columns.join(", ")}) VALUES (${columns.map((_, i) => `?${i + 1}`).join(", ")})`).bind(...columns.map((column) => row[column])));
      }
    }
  }
  await env.DB.batch(statements);
}

/** The runbook's step, exactly as the operator runs it. */
async function runbook(): Promise<string> {
  await env.DB.prepare(bumpSql).run();
  const row = await env.DB.prepare("SELECT epoch FROM sync_epoch WHERE id = 1").first<{ epoch: number }>();
  return String(row!.epoch);
}

const pause = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));

beforeEach(async () => {
  for (const table of [syncCalendarLinks, syncSites, syncSavedItems, syncListItems, syncListenLinks, syncSettings, syncState, syncEpoch, entitlements, verification, session, accountTable, user]) {
    await db().delete(table);
  }
});

afterEach(() => {
  vi.restoreAllMocks();
});

const T0 = Date.UTC(2026, 10, 1, 12, 0, 0);
const LINK = "https://calendar.google.com/calendar/ical/someone%40gmail.com/private-0123456789abcdef0123456789abcdef/basic.ics";
const uuid = () => crypto.randomUUID();

const item = (id: string, updatedAt: number, title = "Go outside") => ({ id, updatedAt, kind: "do", title, isDone: false, createdAt: T0 });
const link = (id: string, updatedAt: number) => ({ id, updatedAt, name: "Family", url: LINK, createdAt: T0 });
async function site(url: string, updatedAt: number) {
  return { id: await uuidV5(url), updatedAt, url, title: "Example News", category: "News", mode: "feed", feedUrl: `${url}feed`, createdAt: T0 };
}
async function saved(articleLink: string, updatedAt: number) {
  return {
    id: await uuidV5(articleLink),
    updatedAt,
    link: articleLink,
    title: "A telescope sees first light",
    source: "Example News",
    published: T0,
    dateSource: "published",
    excerpt: null,
    category: "Space",
    notes: "read later",
    savedAt: T0,
    origin: "site",
    interest: null,
  };
}
const tombstone = (id: string, updatedAt: number) => ({ id, updatedAt, deleted: true });
/** A listen link (task 249): a podcast feed per tag, its ID the UUIDv5 of the canonical form. */
async function listenLink(tag: string, updatedAt: number) {
  const canonical = `https://feeds.example.com/${tag}`;
  return { id: await uuidV5(canonical), updatedAt, kind: "podcast", canonical, opensIn: null, name: "A podcast", createdAt: T0 };
}

const COLLECTIONS = ["/v1/sync/calendar-links", "/v1/sync/sites", "/v1/sync/saved-items", "/v1/sync/list-items", "/v1/sync/listen-links"] as const;
type CollectionPath = (typeof COLLECTIONS)[number];

type Page = { rows: Record<string, unknown>[]; cursor: string; more: boolean; reset: boolean; resetReason: string | null; epoch: string };

async function push(path: CollectionPath, bearer: string, rows: unknown[]) {
  const response = await call("POST", path, bearer, { rows });
  expect(response.status, path).toBe(200);
  const body = (await response.json()) as { results: { outcome: string }[] };
  return body.results.map((result) => result.outcome);
}

async function pull(path: CollectionPath, bearer: string, cursor: string, limit?: number): Promise<Page> {
  const response = await call("GET", `${path}?cursor=${encodeURIComponent(cursor)}${limit ? `&limit=${limit}` : ""}`, bearer);
  expect(response.status, `${path} ${cursor}`).toBe(200);
  return (await response.json()) as Page;
}

/** A full pull from "0" to the end: the rows' IDs, the last cursor, and every page's epoch. */
async function fullPull(path: CollectionPath, bearer: string, limit = 2) {
  const ids: string[] = [];
  const epochs = new Set<string>();
  let cursor = "0";
  for (let guard = 0; guard < 50; guard++) {
    const page = await pull(path, bearer, cursor, limit);
    expect(page.reset).toBe(false);
    expect(page.resetReason).toBeNull();
    epochs.add(page.epoch);
    ids.push(...page.rows.map((row) => String(row.id)));
    cursor = page.cursor;
    if (!page.more) break;
  }
  return { ids, cursor, epochs };
}

/** One row of each collection, `n` list lines. */
async function fill(bearer: string, tag: string, n = 2, at = T0) {
  await push("/v1/sync/calendar-links", bearer, [link(uuid(), at)]);
  await push("/v1/sync/sites", bearer, [await site(`https://${tag}.example.com/`, at)]);
  await push("/v1/sync/saved-items", bearer, [await saved(`https://news.example.com/${tag}`, at)]);
  await push("/v1/sync/listen-links", bearer, [await listenLink(tag, at)]);
  await push("/v1/sync/list-items", bearer, Array.from({ length: n }, (_, i) => item(uuid(), at + i, `${tag} ${i}`)));
}

/** A cursor as a phone of the build before task 241 holds it: `<revision>.<floor>`. */
const legacy = (cursor: string) => cursor.split(".").slice(0, 2).join(".");

const expectRestored = (page: Page, epoch: string, what: string) =>
  expect(page, what).toEqual({ rows: [], cursor: "0", more: false, reset: true, resetReason: "restored", epoch });

// ───────────────────────── restores ─────────────────────────

describe("a restore, then the runbook's step: every old cursor is reset with the reason restored", () => {
  it("restore to empty: every collection's cursor, an empty collection's and an old phone's too, is reset restored; a phone starting afresh then carries on with neither reason", async () => {
    const { bearer } = await account();
    await fill(bearer, "before");
    const cursors: Record<string, string[]> = {};
    for (const path of COLLECTIONS) {
      const { cursor, epochs } = await fullPull(path, bearer);
      expect([...epochs]).toEqual(["0"]);
      expect(cursor).toMatch(/^\d+\.0\.0$/);
      cursors[path] = [cursor, legacy(cursor), cursor.split(".")[0]!];
    }
    // A second account whose list is empty.
    const empty = await account();
    const emptyCursor = (await fullPull("/v1/sync/list-items", empty.bearer)).cursor;
    // An empty collection is no longer answered "0" (the start): its cursor names its epoch and is checked.
    expect(emptyCursor).toBe("0.0.0");

    await restoreTo("empty");
    // Before the step: a cursor ahead of the counter is already restored, but an empty collection's cursor cannot be told apart.
    expect((await pull("/v1/sync/list-items", bearer, cursors["/v1/sync/list-items"]![0]!)).resetReason).toBe("restored");
    expect((await pull("/v1/sync/list-items", empty.bearer, emptyCursor)).reset).toBe(false);

    const epoch = await runbook();
    expect(epoch).not.toBe("0");
    for (const path of COLLECTIONS) {
      for (const cursor of cursors[path]!) expectRestored(await pull(path, bearer, cursor), epoch, `${path} ${cursor}`);
    }
    expectRestored(await pull("/v1/sync/list-items", empty.bearer, emptyCursor), epoch, "empty collection");
    expectRestored(await pull("/v1/sync/list-items", empty.bearer, "0.0.0"), epoch, "0.0.0");

    // The phone starts again from "0": every page shows the new epoch, and its cursor then carries on with neither reason.
    await fill(bearer, "after");
    for (const path of COLLECTIONS) {
      const again = await fullPull(path, bearer);
      expect([...again.epochs]).toEqual([epoch]);
      expect(again.cursor.endsWith(`.${epoch}`)).toBe(true);
      expect(await pull(path, bearer, again.cursor)).toEqual({ rows: [], cursor: again.cursor, more: false, reset: false, resetReason: null, epoch });
    }
  });

  it("restore to an earlier point: a phone behind the point, one ahead of it, and one whose own push the restore lost are all reset restored, even after the counter climbed back past them", async () => {
    const { bearer } = await account();
    await fill(bearer, "early", 3);
    // Phone A pulls at the point the database will be restored to.
    const atPoint = await fullPull("/v1/sync/list-items", bearer);
    const point = await snapshot();
    // Phone B adds rows and pulls after the point; phone A pushes after its pull (its cursor lags behind its own push).
    await push("/v1/sync/list-items", bearer, [item(uuid(), T0 + 10, "B's line")]);
    const ahead = await fullPull("/v1/sync/list-items", bearer);
    const lostId = uuid();
    expect(await push("/v1/sync/list-items", bearer, [item(lostId, T0 + 11, "A's newest line")])).toEqual(["applied"]);

    await restoreTo(point);
    // Other phones write after the restore, so the account's counter passes every cursor in the wild.
    await push("/v1/sync/list-items", bearer, Array.from({ length: 6 }, (_, i) => item(uuid(), T0 + 20 + i, `after ${i}`)));
    // Without the step the restore goes unnoticed: both cursors carry on, and A's lost line is never asked for.
    for (const cursor of [atPoint.cursor, ahead.cursor]) {
      const page = await pull("/v1/sync/list-items", bearer, cursor, 200);
      expect(page.reset, cursor).toBe(false);
      expect(page.rows.map((row) => row.id)).not.toContain(lostId);
    }

    const epoch = await runbook();
    for (const cursor of [atPoint.cursor, ahead.cursor, legacy(atPoint.cursor), legacy(ahead.cursor)]) {
      expectRestored(await pull("/v1/sync/list-items", bearer, cursor), epoch, cursor);
    }
    // Every other collection's old cursor too, though nothing in them changed after the point.
    for (const path of COLLECTIONS) {
      const old = formatCursor({ revision: 1, floor: 0, epoch: 0 });
      expect((await pull(path, bearer, old)).resetReason, path).toBe("restored");
    }
    // A full pull from "0" lacks A's lost line: the phone, told restored, uploads it again instead of removing it.
    const full = await fullPull("/v1/sync/list-items", bearer);
    expect(full.ids).not.toContain(lostId);
    expect([...full.epochs]).toEqual([epoch]);
    expect(await push("/v1/sync/list-items", bearer, [item(lostId, T0 + 11, "A's newest line")])).toEqual(["applied"]);
    const next = await pull("/v1/sync/list-items", bearer, full.cursor);
    expect(next.reset).toBe(false);
    expect(next.rows.map((row) => row.id)).toEqual([lostId]);
  });

  it("a restore to before an earlier run of the step, then the step again: the new epoch matches no epoch ever given out", async () => {
    const { bearer } = await account();
    await fill(bearer, "one");
    const before = Date.now();
    const e1 = await runbook();
    expect(Number(e1)).toBeGreaterThanOrEqual(before - 1);
    expect(Number(e1)).toBeLessThanOrEqual(Date.now() + 1);
    const c1 = (await fullPull("/v1/sync/sites", bearer)).cursor;
    expect(c1.endsWith(`.${e1}`)).toBe(true);
    const point = await snapshot();
    await pause(5);
    const e2 = await runbook();
    expect(Number(e2)).toBeGreaterThan(Number(e1));
    const c2 = (await fullPull("/v1/sync/sites", bearer)).cursor;

    // The restore rolls the epoch back to e1 with everything else.
    await restoreTo(point);
    expect((await env.DB.prepare("SELECT epoch FROM sync_epoch").first<{ epoch: number }>())!.epoch).toBe(Number(e1));
    expect((await pull("/v1/sync/sites", bearer, c1)).reset).toBe(false); // not noticed before the step
    expect((await pull("/v1/sync/sites", bearer, c2)).resetReason).toBe("restored"); // another epoch than the restored one

    await pause(5);
    const e3 = await runbook();
    expect(["0", e1, e2]).not.toContain(e3);
    expect(Number(e3)).toBeGreaterThan(Number(e2));
    for (const cursor of [c1, c2, legacy(c1), "1.0"]) expectRestored(await pull("/v1/sync/sites", bearer, cursor), e3, cursor);
  });

  it("the step on a database where it never ran writes the one row; run again, the epoch only rises; a clock behind the stored value still moves it", async () => {
    expect(await env.DB.prepare("SELECT count(*) AS n FROM sync_epoch").first<{ n: number }>()).toEqual({ n: 0 });
    const e1 = Number(await runbook());
    const e2 = Number(await runbook());
    expect(e2).toBeGreaterThan(e1);
    // A stored value ahead of the clock: the step gives one more, never the same.
    const ahead = Date.now() + 365 * DAY;
    await env.DB.prepare("UPDATE sync_epoch SET epoch = ?1").bind(ahead).run();
    expect(Number(await runbook())).toBe(ahead + 1);
    const rows = await env.DB.prepare("SELECT id, changed_at FROM sync_epoch").all<{ id: number; changed_at: number }>();
    expect(rows.results).toHaveLength(1);
    expect(rows.results[0]!.id).toBe(1);
    expect(Math.abs(rows.results[0]!.changed_at - Date.now())).toBeLessThan(MINUTE);
  });

  it("a restore that lowered a table's floor is restored, never tombstones_dropped, even before the step", async () => {
    const { bearer } = await account();
    await push("/v1/sync/list-items", bearer, [item(uuid(), T0, "kept")]);
    const old = uuid();
    await push("/v1/sync/list-items", bearer, [tombstone(old, T0)]);
    const point = await snapshot();
    await env.DB.prepare("UPDATE sync_list_items SET changed_at = ?1 WHERE id = ?2").bind(Date.now() - TOMBSTONE_MAX_AGE_MS - MINUTE, old).run();
    await push("/v1/sync/list-items", bearer, [item(uuid(), T0, "purges")]);
    const afterPurge = await fullPull("/v1/sync/list-items", bearer);
    expect(Number(afterPurge.cursor.split(".")[1])).toBeGreaterThan(0);
    await restoreTo(point);
    // Writes after the restore lift the counter past the cursor, so only the floor gives the restore away.
    await push("/v1/sync/list-items", bearer, Array.from({ length: 3 }, (_, i) => item(uuid(), T0 + 5 + i, `after ${i}`)));
    // The floor in the cursor is above the server's: floors only rise, so only a restore does this.
    expect((await pull("/v1/sync/list-items", bearer, afterPurge.cursor)).resetReason).toBe("restored");
  });
});

// ───────────────────────── dropped tombstones ─────────────────────────

describe("dropped deletions: the reason tombstones_dropped, and a normal phone gets neither", () => {
  async function ageTombstone(id: string) {
    await env.DB.prepare("UPDATE sync_list_items SET changed_at = ?1 WHERE id = ?2").bind(Date.now() - TOMBSTONE_MAX_AGE_MS - MINUTE, id).run();
  }

  for (const withEpoch of [false, true]) {
    it(`a phone away past the tombstone lifetime is reset tombstones_dropped; one that saw the deletion carries on (${withEpoch ? "after a runbook step" : "epoch 0"})`, async () => {
      const epoch = withEpoch ? await runbook() : "0";
      const { bearer } = await account();
      const doomed = uuid();
      await push("/v1/sync/list-items", bearer, [item(doomed, T0, "deleted elsewhere"), item(uuid(), T0, "stays")]);
      // Phone A pulls, then goes away.
      const away = await fullPull("/v1/sync/list-items", bearer);
      await push("/v1/sync/list-items", bearer, [tombstone(doomed, T0 + 1)]);
      // Phone C pulls the deletion before it is dropped.
      const sawIt = await fullPull("/v1/sync/list-items", bearer);
      // 90 days on, the next push drops the tombstone.
      await ageTombstone(doomed);
      await push("/v1/sync/list-items", bearer, [item(uuid(), T0 + 2, "later")]);

      const reset = await pull("/v1/sync/list-items", bearer, away.cursor);
      expect(reset).toEqual({ rows: [], cursor: "0", more: false, reset: true, resetReason: "tombstones_dropped", epoch });
      expect((await pull("/v1/sync/list-items", bearer, legacy(away.cursor))).resetReason).toBe(withEpoch ? "restored" : "tombstones_dropped");
      // The normal phone: neither reason.
      const normal = await pull("/v1/sync/list-items", bearer, sawIt.cursor);
      expect(normal.reset).toBe(false);
      expect(normal.resetReason).toBeNull();
      // The full pull that follows the reset lacks the deleted row (the phone may remove it), and all its pages show the reset's epoch.
      const full = await fullPull("/v1/sync/list-items", bearer);
      expect(full.ids).not.toContain(doomed);
      expect([...full.epochs]).toEqual([epoch]);
    });
  }

  it("a full pull under way can itself be answered tombstones_dropped (the phone must not take that as a licence to remove: the reason answers the page cursor, not the phone's stored one)", async () => {
    const { bearer } = await account();
    const doomed = uuid();
    await push("/v1/sync/list-items", bearer, [item(uuid(), T0, "a"), item(uuid(), T0, "b"), tombstone(doomed, T0)]);
    // Page 1 of a full pull from "0" (say, after a restored reset).
    const first = await pull("/v1/sync/list-items", bearer, "0", 1);
    expect(first.more).toBe(true);
    // Another phone's push drops the tombstone meanwhile.
    await ageTombstone(doomed);
    await push("/v1/sync/list-items", bearer, [item(uuid(), T0 + 1, "c")]);
    const second = await pull("/v1/sync/list-items", bearer, first.cursor, 1);
    expect(second).toMatchObject({ reset: true, resetReason: "tombstones_dropped", epoch: "0" });
  });

  it("deletions past a table's cap are tombstones_dropped too", async () => {
    const { bearer } = await account();
    await push("/v1/sync/calendar-links", bearer, [link(uuid(), T0)]);
    const early = await fullPull("/v1/sync/calendar-links", bearer);
    const cap = SYNC_TABLES.calendarLinks.cap;
    await push("/v1/sync/calendar-links", bearer, Array.from({ length: cap + 2 }, (_, i) => tombstone(uuid(), T0 + i)));
    expect((await pull("/v1/sync/calendar-links", bearer, early.cursor)).resetReason).toBe("tombstones_dropped");
  });

  it("resetReasonFor: restored wins over tombstones_dropped; an unchanged floor or a cursor at the floor carries on", () => {
    const state = { revision: 50, floor: 20, epoch: 7 };
    expect(resetReasonFor({ revision: 30, floor: 20, epoch: 7 }, state)).toBeNull();
    expect(resetReasonFor({ revision: 10, floor: 20, epoch: 7 }, state)).toBeNull(); // a pull from "0" after the drop
    expect(resetReasonFor({ revision: 20, floor: 10, epoch: 7 }, state)).toBeNull(); // saw everything up to the floor
    expect(resetReasonFor({ revision: 10, floor: 5, epoch: 7 }, state)).toBe("tombstones_dropped");
    expect(resetReasonFor({ revision: 10, floor: 5, epoch: 8 }, state)).toBe("restored");
    expect(resetReasonFor({ revision: 51, floor: 20, epoch: 7 }, state)).toBe("restored");
    expect(resetReasonFor({ revision: 30, floor: 21, epoch: 7 }, state)).toBe("restored");
    expect(resetReasonFor({ revision: 0, floor: 0, epoch: 7 }, { revision: 0, floor: 0, epoch: 7 })).toBeNull();
  });
});

// ───────────────────────── cursors ─────────────────────────

describe("cursors: old phones' forms keep working, parsing stays strict and bounded", () => {
  it("reads the start, a bare revision, the two-part form of old phones and the three-part form", () => {
    expect(parseCursor("0")).toEqual({ revision: 0, floor: 0, epoch: 0 });
    expect(parseCursor("5")).toEqual({ revision: 5, floor: 0, epoch: 0 });
    expect(parseCursor("5.3")).toEqual({ revision: 5, floor: 3, epoch: 0 });
    expect(parseCursor("5.3.1795900000000")).toEqual({ revision: 5, floor: 3, epoch: 1795900000000 });
    expect(formatCursor({ revision: 0, floor: 0, epoch: 0 })).toBe("0.0.0");
    // Sixteen digits a part is the bound; a value past the largest safe integer is not a cursor.
    expect(parseCursor(`${"1".repeat(16)}.0.0`)).toEqual({ revision: 1111111111111111, floor: 0, epoch: 0 });
    for (const bad of ["", " 1", "1 ", "01", "1.", ".1", "1..2", "-1", "+1", "1.2.3.4", "1.2.x", "1e3", "0x10", "1.02", "1.2.03", "9".repeat(17), "1.2.9007199254740993", `${"1".repeat(16)}.0.${"9".repeat(16)}`]) {
      expect(parseCursor(bad), bad).toBeNull();
    }
  });

  it("an old phone's cursors carry on unchanged until a restore; malformed ones are a fixed 400 that reads nothing", async () => {
    const { bearer } = await account();
    await push("/v1/sync/list-items", bearer, [item(uuid(), T0, "a"), item(uuid(), T0, "b")]);
    const { cursor } = await fullPull("/v1/sync/list-items", bearer);
    const newer = uuid();
    await push("/v1/sync/list-items", bearer, [item(newer, T0 + 1, "c")]);
    for (const old of [legacy(cursor), cursor.split(".")[0]!]) {
      const page = await pull("/v1/sync/list-items", bearer, old);
      expect(page.reset, old).toBe(false);
      expect(page.rows.map((row) => row.id)).toEqual([newer]);
      expect(page.cursor).toMatch(/^\d+\.0\.0$/);
    }
    for (const bad of ["1.2.3.4", "01", "1.2.x", "9".repeat(17), "1.2.9007199254740993", ""]) {
      const response = await call("GET", `/v1/sync/list-items?cursor=${encodeURIComponent(bad)}`, bearer);
      expect(response.status, bad).toBe(400);
      expect(await response.json()).toEqual({ error: "invalid_request", message: "The sync request is not in the expected form" });
    }
  });

  it("a cursor from another epoch still meets the gate first: no session 401; a signed-in account, with an old expired entitlement row or none, gets the reset (task 256)", async () => {
    const epoch = await runbook();
    const withOldRow = await account();
    await insertRow(withOldRow.userId, { state: "expired", expiresAt: Date.now() - DAY, confirmedAt: Date.now() });
    const withNone = await account();
    const { problems } = stubOutbound();
    expect((await call("GET", "/v1/sync/list-items?cursor=5.0.0", null)).status).toBe(401);
    expectRestored(await pull("/v1/sync/list-items", withOldRow.bearer, "5.0.0"), epoch, "an old expired row");
    expectRestored(await pull("/v1/sync/list-items", withNone.bearer, "5.0.0"), epoch, "no row");
    expect(problems).toEqual([]);
  });
});

// ───────────────────────── settings ─────────────────────────

describe("settings carry the epoch too (they have no cursor)", () => {
  it("answers the epoch, and a new one after the runbook's step", async () => {
    const { bearer } = await account();
    await call("POST", "/v1/sync/settings", bearer, { zip: { value: "10001", updatedAt: T0 } });
    const first = (await (await call("GET", "/v1/sync/settings", bearer)).json()) as Record<string, unknown>;
    expect(first).toEqual({ zip: { value: "10001", updatedAt: T0 }, epoch: "0" });
    const epoch = await runbook();
    const second = (await (await call("GET", "/v1/sync/settings", bearer)).json()) as Record<string, unknown>;
    expect(second).toEqual({ zip: { value: "10001", updatedAt: T0 }, epoch });
  });
});
