import { env } from "cloudflare:workers";
import { eq } from "drizzle-orm";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import playlistFeed from "./fixtures/listen/playlist.xml?raw";
import podcastFeed from "./fixtures/listen/podcast.xml?raw";
import { account as accountTable, entitlements, session, syncListenLinks, syncState, user, verification } from "../src/db/schema.ts";
import { uuidV5 } from "../src/lib/sync-ids.ts";
import { SYNC_TABLES, TOMBSTONE_MAX_AGE_MS } from "../src/lib/sync-store.ts";
import { startWorker } from "./start-worker.ts";
import { HOUR, account, bindings, call, db, setUpWorld } from "./sync-world.ts";

startWorker();
setUpWorld();

// The fifth sync collection (task 249): /v1/sync/listen-links. The gate (401,
// 403, 503), every old cursor after a restore and account deletion are also
// covered by the shared lists in test/sync.test.ts, test/sync-restore.test.ts
// and test/account.test.ts.

const PATH = "/v1/sync/listen-links";
const T0 = Date.UTC(2026, 10, 1, 12, 0, 0);
const CHANNEL = "UCGq-a57w-aPwyi3pW7XLiHw";
const PLAYLIST = "PLSGWp60h5B1Y";
const PODCAST = "https://feeds.example.com/startalk";

beforeEach(async () => {
  for (const table of [syncListenLinks, syncState, entitlements, verification, session, accountTable, user]) await db().delete(table);
  const listed = await env.CACHE.list({ prefix: "listen:" });
  await Promise.all(listed.keys.map((key) => env.CACHE.delete(key.name)));
});

afterEach(() => {
  vi.restoreAllMocks();
});

async function row(kind: string, canonical: string, updatedAt = T0, extra: Record<string, unknown> = {}) {
  return { id: await uuidV5(canonical), updatedAt, kind, canonical, opensIn: kind === "youtube_playlist" ? "youtube_music" : null, name: "A name", createdAt: T0, ...extra };
}
const tombstone = (id: string, updatedAt: number) => ({ id, updatedAt, deleted: true });

async function push(bearer: string, rows: unknown[]) {
  const response = await call("POST", PATH, bearer, { rows });
  return { status: response.status, body: (await response.json()) as { results: { id: string; outcome: string }[]; error?: string } };
}
async function pull(bearer: string, cursor = "0", limit?: number) {
  const response = await call("GET", `${PATH}?cursor=${cursor}${limit ? `&limit=${limit}` : ""}`, bearer);
  return { status: response.status, body: (await response.json()) as { rows: Record<string, unknown>[]; cursor: string; more: boolean; reset: boolean; resetReason: string | null; epoch: string } };
}

describe("/v1/sync/listen-links", () => {
  it("IDs are the UUIDv5 of the canonical form (one link on two phones is one row); a pinned vector for the phone", async () => {
    // The vector the phone task (#250) checks its own UUIDv5 against.
    // Checked against Python's uuid.uuid5 with the same namespace.
    expect(await uuidV5(CHANNEL)).toBe("886e0b76-2ebb-58b7-a620-fd96999fa6ce");
    expect(await uuidV5(PLAYLIST)).toBe("a701ced6-ac55-5488-a4a4-88fa538f6002");
    expect(await uuidV5("https://feeds.simplecast.com/4T39_jAj")).toBe("6d7e8960-539d-5068-89c2-c7e11bf52756");
    const { bearer } = await account();
    const first = await push(bearer, [await row("youtube_channel", CHANNEL)]);
    expect(first.body.results[0]!.outcome).toBe("applied");
    // The time stored (task 241 round 2), shared with the other collections.
    expect((first.body.results[0] as { updatedAt?: number }).updatedAt).toBe(T0);
    // A second phone adds the same channel later: the same row, updated.
    const second = await push(bearer, [await row("youtube_channel", CHANNEL, T0 + 1, { name: "Renamed" })]);
    expect(second.body.results[0]!.outcome).toBe("applied");
    const page = await pull(bearer);
    expect(page.body.rows).toEqual([{ id: await uuidV5(CHANNEL), updatedAt: T0 + 1, deleted: false, kind: "youtube_channel", canonical: CHANNEL, opensIn: null, name: "Renamed", createdAt: T0 }]);
    // An ID that is not the UUIDv5 of canonical, in either case of mistake, is the fixed 400.
    expect((await push(bearer, [{ ...(await row("podcast", PODCAST)), id: crypto.randomUUID() }])).status).toBe(400);
    expect((await push(bearer, [{ ...(await row("podcast", PODCAST)), id: await uuidV5(`podcast:${PODCAST}`) }])).status).toBe(400);
  });

  it("refuses a canonical form that does not fit its kind, and opensIn on anything but a playlist (400, nothing stored)", async () => {
    const { bearer } = await account();
    const bad = [
      await row("youtube_channel", PLAYLIST),
      await row("youtube_channel", "UCshort"),
      await row("youtube_playlist", CHANNEL),
      await row("youtube_playlist", PODCAST),
      await row("podcast", CHANNEL),
      await row("podcast", "http://feeds.example.com/startalk"),
      await row("youtube_channel", CHANNEL, T0, { opensIn: "youtube" }),
      await row("podcast", PODCAST, T0, { opensIn: "youtube_music" }),
      await row("youtube_playlist", PLAYLIST, T0, { opensIn: "spotify" }),
      await row("video", CHANNEL),
      await row("podcast", "https://feeds.example.com/a b"),
      await row("podcast", PODCAST, T0, { name: "x".repeat(241) }),
      await row("podcast", PODCAST, T0, { name: "a ‮ b" }),
      // Task 251: the feed route's host checks (no private or local host, not a YouTube-family host).
      await row("podcast", "https://127.0.0.1/feed"),
      await row("podcast", "https://localhost/feed"),
      await row("podcast", "https://10.0.0.1/feed"),
      await row("podcast", "https://169.254.169.254/latest/meta-data"),
      await row("podcast", "https://[::1]/feed"),
      await row("podcast", "https://feeds.example.com:8443/feed"),
      await row("podcast", "https://u:p@feeds.example.com/feed"),
      await row("podcast", `https://www.youtube.com/feeds/videos.xml?channel_id=${CHANNEL}`),
      await row("podcast", "https://YOUTUBE.COM./x"),
      await row("podcast", "https://youtu.be/x"),
      await row("podcast", "https://music.youtube.com/x"),
      await row("podcast", "https://www.youtube-nocookie.com/x"),
    ];
    for (const one of bad) {
      const answer = await push(bearer, [one]);
      expect(answer.status, JSON.stringify(one)).toBe(400);
      expect(answer.body).toEqual({ error: "invalid_request", message: "The sync request is not in the expected form" });
    }
    expect(await db().select().from(syncListenLinks)).toEqual([]);
    // A playlist may leave opensIn out or send null (youtube).
    const { opensIn: _left, ...noOpensIn } = await row("youtube_playlist", PLAYLIST);
    expect((await push(bearer, [noOpensIn])).body.results[0]!.outcome).toBe("applied");
    expect((await pull(bearer)).body.rows[0]).toMatchObject({ opensIn: null });
    // Ordinary feed addresses, the starter podcast among them, still pass.
    for (const canonical of ["https://feeds.simplecast.com/4T39_jAj", PODCAST, "https://feeds.megaphone.fm/abc?x=1", "https://anchor.fm/s/abc123/podcast/rss"]) {
      expect((await push(bearer, [await row("podcast", canonical)])).body.results[0]!.outcome, canonical).toBe("applied");
    }
  });

  it("holds 20 live links per account: the 21st is limit_reached on its own; edits and deletions at the limit apply", async () => {
    const { bearer } = await account();
    expect(SYNC_TABLES.listenLinks.cap).toBe(20);
    const rows = await Promise.all(Array.from({ length: 21 }, (_, i) => row("podcast", `https://feeds.example.com/show-${i}`, T0 + i)));
    const answer = await push(bearer, rows);
    expect(answer.body.results.map((result) => result.outcome)).toEqual([...Array<string>(20).fill("applied"), "limit_reached"]);
    expect((await push(bearer, [{ ...rows[0]!, updatedAt: T0 + HOUR, name: "Edited" }])).body.results[0]!.outcome).toBe("applied");
    expect((await push(bearer, [tombstone(rows[1]!.id, T0 + HOUR)])).body.results[0]!.outcome).toBe("applied");
    expect((await push(bearer, [rows[20]!])).body.results[0]!.outcome).toBe("applied");
  });

  it("a deletion is a tombstone with every field null; it wins a tie; it reaches the other phone by cursor", async () => {
    const { bearer } = await account();
    const live = await row("youtube_playlist", PLAYLIST);
    await push(bearer, [live]);
    const before = await pull(bearer);
    expect((await push(bearer, [tombstone(live.id, T0)])).body.results[0]!.outcome).toBe("applied");
    const after = await pull(bearer, before.body.cursor);
    expect(after.body.rows).toEqual([{ id: live.id, updatedAt: T0, deleted: true, kind: null, canonical: null, opensIn: null, name: null, createdAt: null }]);
    const stored = await db().select().from(syncListenLinks);
    expect(stored[0]).toMatchObject({ kind: null, canonical: null, opensIn: null, name: null });
    // A live row of the same time does not bring it back.
    expect((await push(bearer, [live])).body.results[0]!.outcome).toBe("stale");
  });

  it("drops tombstones after 90 days and answers the phone that was away reset with the reason tombstones_dropped", async () => {
    const { bearer } = await account();
    const live = await row("podcast", PODCAST);
    await push(bearer, [live]);
    const away = (await pull(bearer)).body.cursor;
    await push(bearer, [tombstone(live.id, T0 + 1)]);
    // The tombstone was written long ago.
    await env.DB.prepare("UPDATE sync_listen_links SET changed_at = ?1").bind(Date.now() - TOMBSTONE_MAX_AGE_MS - HOUR).run();
    await push(bearer, [await row("youtube_channel", CHANNEL, T0 + 2)]);
    const page = await pull(bearer, away);
    expect(page.body).toMatchObject({ rows: [], cursor: "0", reset: true, resetReason: "tombstones_dropped", epoch: "0" });
    expect((await db().select().from(syncListenLinks)).map((stored) => stored.canonical)).toEqual([CHANNEL]);
  });

  it("each account's links are its own, and go with the account", async () => {
    const a = await account();
    const b = await account();
    const link = await row("youtube_channel", CHANNEL);
    await push(a.bearer, [link]);
    expect((await pull(b.bearer)).body.rows).toEqual([]);
    await push(b.bearer, [tombstone(link.id, T0 + HOUR)]);
    expect((await pull(a.bearer)).body.rows[0]).toMatchObject({ deleted: false, canonical: CHANNEL });
    await db().delete(user).where(eq(user.id, a.userId));
    const left = await db().select().from(syncListenLinks);
    expect(left.map((stored) => stored.userId)).toEqual([b.userId]);
  });

  it("refuses without a session (401); a session is all it needs: an account with no entitlement row syncs (task 256)", async () => {
    const body = { rows: [await row("youtube_channel", CHANNEL)] };
    expect((await call("POST", PATH, null, body)).status).toBe(401);
    expect((await call("GET", PATH, null)).status).toBe(401);
    const free = await account();
    expect(await db().select().from(entitlements).where(eq(entitlements.userId, free.userId))).toEqual([]);
    expect((await call("POST", PATH, free.bearer, body)).status).toBe(200);
    expect((await pull(free.bearer)).body.rows[0]).toMatchObject({ deleted: false, canonical: CHANNEL });
  });

  it("what /v1/listen/resolve answers can be pushed exactly as it is, for each kind, even with hostile text", async () => {
    const hostile = (text: string) => text.replace("<title>lindsay.making</title>", "").replace("<name>lindsay.making</name>", "<name> ‍lindsay​.making‮ &#x200D; </name>");
    const podcastName = podcastFeed.replace("<title>StarTalk Radio</title>", `<title>‍Star ${"\u{1F468}‍\u{1F469}".repeat(80)}</title>`);
    const { bearer } = await account();
    vi.spyOn(globalThis, "fetch").mockImplementation(async (input) => {
      const url = new Request(input as RequestInfo).url;
      if (url === `https://www.youtube.com/feeds/videos.xml?playlist_id=${PLAYLIST}`) return new Response(hostile(playlistFeed), { headers: { "content-type": "text/xml" } });
      if (url === PODCAST) return new Response(podcastName, { headers: { "content-type": "application/rss+xml" } });
      throw new Error(`Unexpected outbound request ${url}`);
    });
    for (const pasted of [`https://music.youtube.com/playlist?list=${PLAYLIST}`, PODCAST]) {
      const response = await call("POST", "/v1/listen/resolve", null, { url: pasted }, bindings());
      const resolved = (await response.json()) as { ok: boolean; kind: string; canonical: string; opensIn?: string; name: string };
      expect(resolved.ok, pasted).toBe(true);
      const synced = { id: await uuidV5(resolved.canonical), updatedAt: T0, kind: resolved.kind, canonical: resolved.canonical, opensIn: resolved.opensIn ?? null, name: resolved.name, createdAt: T0 };
      const answer = await push(bearer, [synced]);
      expect(answer.status, `${pasted} ${JSON.stringify(resolved.name)}`).toBe(200);
      expect(answer.body.results[0]!.outcome).toBe("applied");
    }
  });
});
