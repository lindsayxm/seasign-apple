import { env, exports } from "cloudflare:workers";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
// Written by hand in the shape of the real answers described in plans/2026-11-30-listen.md; nothing was fetched from YouTube or a podcast host.
import channelPage from "./fixtures/listen/channel-page.html?raw";
import playlistFeed from "./fixtures/listen/playlist.xml?raw";
import podcastFeed from "./fixtures/listen/podcast.xml?raw";
import uploadsAll from "./fixtures/listen/uploads-all.xml?raw";
import uploadsRegular from "./fixtures/listen/uploads-regular.xml?raw";
import { app } from "../src/app.ts";
import { CHANNEL_PAGE_MAX_BYTES, PODCAST_READ_BYTES, completeItems, listenCacheKey, listenText, parseListenLink } from "../src/lib/listen.ts";
import { parseDuration } from "../src/lib/feed-parse.ts";
import { startWorker } from "./start-worker.ts";

startWorker();

// Listen (task 249): every outbound request is answered from a table of exact
// addresses; anything else fails the test, so nothing reaches YouTube or a
// podcast host.

const CHANNEL = "UCGq-a57w-aPwyi3pW7XLiHw";
const PLAYLIST = "PLSGWp60h5B1Y";
const YT = "https://www.youtube.com";
const PAGE = `${YT}/@TheDiaryOfACEO/videos`;
const REGULAR = `${YT}/feeds/videos.xml?playlist_id=UULF${CHANNEL.slice(2)}`;
const ALL = `${YT}/feeds/videos.xml?channel_id=${CHANNEL}`;
const PLAYLIST_FEED = `${YT}/feeds/videos.xml?playlist_id=${PLAYLIST}`;
const PODCAST = "https://feeds.example.com/startalk";
const NEWEST_REGULAR = "The Sleep Expert: Do Not Use Melatonin & Why You Wake Up At 3am!";

type Reply = () => Response | Promise<Response>;
const atom = (text: string): Reply => () => new Response(text, { headers: { "content-type": "text/xml; charset=UTF-8" } });
const rss = (text: string): Reply => () => new Response(text, { headers: { "content-type": "application/rss+xml; charset=utf-8" } });
const html = (text: string): Reply => () => new Response(text, { headers: { "content-type": "text/html; charset=utf-8" } });
const status = (code: number, headers: Record<string, string> = {}): Reply => () => new Response("no", { status: code, headers });

/** Replaces outbound fetch with a table of exact URLs. Any other request fails. */
function mockWeb(replies: Record<string, Reply>) {
  return vi.spyOn(globalThis, "fetch").mockImplementation(async (input, init) => {
    const request = new Request(input, init);
    const reply = replies[request.url];
    if (!reply) throw new Error(`Unexpected outbound request`);
    return reply();
  });
}
const requested = (spy: ReturnType<typeof mockWeb>) => spy.mock.calls.map(([input]) => String(input));

/** A body sent in the given pieces, which records whether it was cancelled and how many pieces were pulled. */
function streamed(pieces: string[], contentType = "text/html; charset=utf-8") {
  const state = { cancelled: false, pulled: 0 };
  const encoder = new TextEncoder();
  const body = new ReadableStream<Uint8Array>({
    pull(controller) {
      const piece = pieces[state.pulled];
      state.pulled += 1;
      if (piece === undefined) controller.close();
      else controller.enqueue(encoder.encode(piece));
    },
    cancel() {
      state.cancelled = true;
    },
  });
  return { state, reply: () => new Response(body, { headers: { "content-type": contentType } }) };
}

const postJson = (path: string, body: unknown, contentType = "application/json") =>
  exports.default.fetch(`https://example.com${path}`, { method: "POST", headers: { "content-type": contentType }, body: typeof body === "string" ? body : JSON.stringify(body) });

async function resolve(url: string): Promise<Record<string, unknown>> {
  const response = await postJson("/v1/listen/resolve", { url });
  expect(response.status).toBe(200);
  return (await response.json()) as Record<string, unknown>;
}

type Row = Record<string, unknown>;
async function feed(links: unknown[]): Promise<Row[]> {
  const response = await postJson("/v1/listen/feed", { links });
  expect(response.status).toBe(200);
  return ((await response.json()) as { rows: Row[] }).rows;
}

async function clearCache() {
  const listed = await env.CACHE.list({ prefix: "listen:" });
  await Promise.all(listed.keys.map((key) => env.CACHE.delete(key.name)));
}

beforeEach(async () => {
  await clearCache();
  vi.useFakeTimers({ toFake: ["Date"] });
  vi.setSystemTime(new Date("2026-11-30T12:00:00Z"));
});

afterEach(() => {
  vi.useRealTimers();
  vi.restoreAllMocks();
});

describe("POST /v1/listen/resolve: YouTube", () => {
  it("a YouTube Music playlist link gives 'owner - playlist name' from the playlist's feed, and opens in YouTube Music", async () => {
    const spy = mockWeb({ [PLAYLIST_FEED]: atom(playlistFeed) });
    const body = await resolve(`https://music.youtube.com/playlist?list=${PLAYLIST}&si=AbCdEf`);
    expect(body).toEqual({
      ok: true,
      kind: "youtube_playlist",
      canonical: PLAYLIST,
      opensIn: "youtube_music",
      name: "lindsay.making",
      title: "hum@n_3l3m3nts",
      url: `https://music.youtube.com/playlist?list=${PLAYLIST}`,
    });
    expect(`${body.name} - ${body.title}`).toBe("lindsay.making - hum@n_3l3m3nts");
    // Only the fixed host, with an address built from the checked ID.
    expect(requested(spy)).toEqual([PLAYLIST_FEED]);
  });

  it("a youtube.com playlist link opens in YouTube", async () => {
    mockWeb({ [PLAYLIST_FEED]: atom(playlistFeed) });
    for (const link of [`https://www.youtube.com/playlist?list=${PLAYLIST}`, `youtube.com/playlist?list=${PLAYLIST}`, `http://m.youtube.com/playlist?list=${PLAYLIST}`]) {
      const body = await resolve(link);
      expect(body, link).toMatchObject({ ok: true, kind: "youtube_playlist", canonical: PLAYLIST, opensIn: "youtube", url: `${YT}/playlist?list=${PLAYLIST}` });
    }
  });

  it("a handle's videos page gives 'channel - newest regular video': the page for the channel ID, then the regular-videos list", async () => {
    const spy = mockWeb({ [PAGE]: html(channelPage), [REGULAR]: atom(uploadsRegular) });
    const body = await resolve("https://www.youtube.com/@TheDiaryOfACEO/videos");
    expect(body).toEqual({
      ok: true,
      kind: "youtube_channel",
      canonical: CHANNEL,
      name: "The Diary Of A CEO",
      title: NEWEST_REGULAR,
      url: `${YT}/watch?v=RegNew00001`,
      published: "2026-11-27T06:00:00Z",
      videos: "regular",
    });
    expect(`${body.name} - ${body.title}`).toBe(`The Diary Of A CEO - ${NEWEST_REGULAR}`);
    expect(requested(spy)).toEqual([PAGE, REGULAR]);
  });

  it("reads every handle form the same way, always asking www.youtube.com/@handle/videos", async () => {
    for (const link of ["youtube.com/@TheDiaryOfACEO", "https://m.youtube.com/@TheDiaryOfACEO/featured", "http://www.youtube.com/@TheDiaryOfACEO", "https://music.youtube.com/@TheDiaryOfACEO"]) {
      const spy = mockWeb({ [PAGE]: html(channelPage), [REGULAR]: atom(uploadsRegular) });
      await clearCache();
      expect(await resolve(link), link).toMatchObject({ ok: true, kind: "youtube_channel", canonical: CHANNEL });
      expect(requested(spy)[0]).toBe(PAGE);
      vi.restoreAllMocks();
    }
  });

  it("a /channel/UC... link needs no page", async () => {
    const spy = mockWeb({ [REGULAR]: atom(uploadsRegular) });
    expect(await resolve(`https://www.youtube.com/channel/${CHANNEL}/videos`)).toMatchObject({ ok: true, kind: "youtube_channel", canonical: CHANNEL, title: NEWEST_REGULAR });
    expect(requested(spy)).toEqual([REGULAR]);
  });

  it("falls back to the channel feed (Shorts included) when the regular-videos list fails, and says so", async () => {
    const spy = mockWeb({ [REGULAR]: status(404), [ALL]: atom(uploadsAll) });
    const body = await resolve(`https://www.youtube.com/channel/${CHANNEL}`);
    expect(body).toMatchObject({ ok: true, name: "The Diary Of A CEO", title: "One sleep tip #shorts", url: `${YT}/watch?v=Short000001`, videos: "all" });
    expect(requested(spy)).toEqual([REGULAR, ALL]);
  });

  it("falls back too when the regular-videos list answers with no videos", async () => {
    const empty = uploadsRegular.replace(/<entry>[\s\S]*<\/entry>/, "");
    mockWeb({ [REGULAR]: atom(empty), [ALL]: atom(uploadsAll) });
    expect(await resolve(`https://www.youtube.com/channel/${CHANNEL}`)).toMatchObject({ ok: true, videos: "all", title: "One sleep tip #shorts" });
  });

  it("picks the newest video by date, not by feed order", async () => {
    const swapped = uploadsRegular.replace(/(<entry>[\s\S]*?<\/entry>)(\s*)(<entry>[\s\S]*?<\/entry>)/, "$3$2$1");
    mockWeb({ [REGULAR]: atom(swapped) });
    expect(await resolve(`https://www.youtube.com/channel/${CHANNEL}`)).toMatchObject({ title: NEWEST_REGULAR, url: `${YT}/watch?v=RegNew00001` });
  });

  it("never builds an address from a video ID of the wrong shape: the channel page is opened instead", async () => {
    const bad = uploadsRegular.replace(/RegNew00001|RegOld00002/g, "x/../../evil");
    mockWeb({ [REGULAR]: atom(bad), [ALL]: atom(bad) });
    const body = await resolve(`https://www.youtube.com/channel/${CHANNEL}`);
    expect(body).toMatchObject({ ok: true, url: `${YT}/channel/${CHANNEL}` });
    expect(body.title).toBeUndefined();
  });

  it("refuses every other YouTube form without fetching anything: videos, youtu.be, /c/, /user/, feeds pasted as addresses, other subdomains, odd handles and IDs", async () => {
    const spy = mockWeb({});
    const links = [
      "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
      `https://www.youtube.com/watch?v=dQw4w9WgXcQ&list=${PLAYLIST}`,
      "https://youtu.be/dQw4w9WgXcQ",
      "https://www.youtube.com/c/SomeName",
      "https://www.youtube.com/user/SomeName",
      `https://www.youtube.com/feeds/videos.xml?channel_id=${CHANNEL}`,
      "https://www.youtube.com/",
      "https://gaming.youtube.com/@TheDiaryOfACEO",
      "https://www.youtube-nocookie.com/@TheDiaryOfACEO",
      "https://www.youtube.com:8443/@TheDiaryOfACEO",
      "https://user:pass@www.youtube.com/@TheDiaryOfACEO",
      "https://www.youtube.com/@ab",
      "https://www.youtube.com/@%E3%81%82%E3%81%84%E3%81%86",
      "https://www.youtube.com/@a%2F..%2Fb",
      "https://www.youtube.com/channel/UCshort",
      `https://www.youtube.com/playlist?list=${CHANNEL}`,
      "https://www.youtube.com/playlist?list=PL%2F..%2Fx",
      "https://www.youtube.com/playlist",
    ];
    for (const link of links) expect(await resolve(link), link).toEqual({ ok: false, error: "unsupported_link" });
    expect(spy).not.toHaveBeenCalled();
  });

  it("finds the channel ID when its marker is split between two pieces of the page, and stops reading there", async () => {
    const marker = `channel_id=${CHANNEL}"`;
    const page = streamed([`<html><head>${"x".repeat(5000)}<link href="https://www.youtube.com/feeds/videos.xml?${marker.slice(0, 20)}`, `${marker.slice(20)}>`, "more", "and more"]);
    mockWeb({ [PAGE]: page.reply, [REGULAR]: atom(uploadsRegular) });
    expect(await resolve("https://www.youtube.com/@TheDiaryOfACEO")).toMatchObject({ ok: true, canonical: CHANNEL });
    expect(page.state.cancelled).toBe(true);
    expect(page.state.pulled).toBeLessThanOrEqual(3);
  });

  it("takes the ID only from its markers, never a bare UC... elsewhere on the page", async () => {
    const other = "UCzzzzzzzzzzzzzzzzzzzzzz";
    const page = `<html><body><a href="/channel/${other}">${other}</a> "channelId":"${other}" ${channelPage}`;
    mockWeb({ [PAGE]: html(page), [REGULAR]: atom(uploadsRegular) });
    expect(await resolve("https://www.youtube.com/@TheDiaryOfACEO")).toMatchObject({ canonical: CHANNEL });
  });

  it("reads the externalId marker too", async () => {
    mockWeb({ [PAGE]: html(`<script>var ytInitialData = {"externalId":"${CHANNEL}"};</script>`), [REGULAR]: atom(uploadsRegular) });
    expect(await resolve("https://www.youtube.com/@TheDiaryOfACEO")).toMatchObject({ canonical: CHANNEL });
  });

  it("gives up after the page cap without the marker (not_found) and stops reading", async () => {
    const piece = "y".repeat(256 * 1024);
    const pieces = Array.from({ length: CHANNEL_PAGE_MAX_BYTES / piece.length + 4 }, () => piece);
    pieces.push(`channel_id=${CHANNEL}"`);
    const page = streamed(pieces);
    const spy = mockWeb({ [PAGE]: page.reply });
    expect(await resolve("https://www.youtube.com/@TheDiaryOfACEO")).toEqual({ ok: false, error: "not_found" });
    expect(page.state.cancelled).toBe(true);
    expect(page.state.pulled).toBeLessThanOrEqual(CHANNEL_PAGE_MAX_BYTES / piece.length + 1);
    expect(requested(spy)).toEqual([PAGE]);
  });

  it("a page without the marker, or an unknown handle (404), is not_found", async () => {
    mockWeb({ [PAGE]: html("<html><body>Nothing here</body></html>") });
    expect(await resolve("https://www.youtube.com/@TheDiaryOfACEO")).toEqual({ ok: false, error: "not_found" });
    vi.restoreAllMocks();
    mockWeb({ [PAGE]: status(404) });
    expect(await resolve("https://www.youtube.com/@TheDiaryOfACEO")).toEqual({ ok: false, error: "not_found" });
    vi.restoreAllMocks();
    mockWeb({ [PLAYLIST_FEED]: status(404) });
    expect(await resolve(`https://www.youtube.com/playlist?list=${PLAYLIST}`)).toEqual({ ok: false, error: "not_found" });
  });

  it("never follows a redirect off www.youtube.com (a consent page): fetch_failed; same-origin redirects are followed", async () => {
    const spy = mockWeb({ [PAGE]: status(302, { location: "https://consent.youtube.com/m?continue=x" }) });
    expect(await resolve("https://www.youtube.com/@TheDiaryOfACEO")).toEqual({ ok: false, error: "fetch_failed" });
    expect(requested(spy)).toEqual([PAGE]);
    vi.restoreAllMocks();
    const lower = `${YT}/@thediaryofaceo/videos`;
    mockWeb({ [PAGE]: status(301, { location: "/@thediaryofaceo/videos" }), [lower]: html(channelPage), [REGULAR]: atom(uploadsRegular) });
    expect(await resolve("https://www.youtube.com/@TheDiaryOfACEO")).toMatchObject({ ok: true, canonical: CHANNEL });
  });

  it("never follows a redirect on www.youtube.com that carries a username or password: fetch_failed", async () => {
    // Task 251: the origin alone matched, so these were followed.
    for (const location of ["https://evil.example@www.youtube.com/x", "https://user:pass@www.youtube.com/x", "https://:pass@www.youtube.com/x"]) {
      const spy = mockWeb({ [PLAYLIST_FEED]: status(302, { location }) });
      expect(await resolve(`https://www.youtube.com/playlist?list=${PLAYLIST}`), location).toEqual({ ok: false, error: "fetch_failed" });
      expect(requested(spy)).toEqual([PLAYLIST_FEED]);
      vi.restoreAllMocks();
    }
  });

  it("refuses a YouTube feed over 1 MB (too_large) and an answer that is not Atom (not_feed)", async () => {
    mockWeb({ [PLAYLIST_FEED]: atom(playlistFeed.replace("</feed>", `<!-- ${"z".repeat(1024 * 1024)} --></feed>`)) });
    expect(await resolve(`https://www.youtube.com/playlist?list=${PLAYLIST}`)).toEqual({ ok: false, error: "too_large" });
    vi.restoreAllMocks();
    mockWeb({ [PLAYLIST_FEED]: rss(podcastFeed) });
    expect(await resolve(`https://www.youtube.com/playlist?list=${PLAYLIST}`)).toEqual({ ok: false, error: "not_feed" });
  });

  it("asks YouTube with a plain GET that names no one, and manual redirects", async () => {
    const spy = mockWeb({ [PAGE]: html(channelPage), [REGULAR]: atom(uploadsRegular) });
    await resolve("https://www.youtube.com/@TheDiaryOfACEO");
    for (const [, init] of spy.mock.calls) {
      expect(init?.method).toBe("GET");
      expect(init?.redirect).toBe("manual");
      expect([...new Headers(init?.headers).keys()].sort()).toEqual(["accept", "user-agent"]);
    }
  });
});

describe("POST /v1/listen/resolve: podcasts", () => {
  it("gives the podcast's title and its newest episode by publication time (the feed is oldest first), with the https audio as given", async () => {
    const spy = mockWeb({ [PODCAST]: rss(podcastFeed) });
    const body = await resolve(PODCAST);
    expect(body).toEqual({
      ok: true,
      kind: "podcast",
      canonical: PODCAST,
      name: "StarTalk Radio",
      title: "Cosmic Queries – Mars Edition",
      url: "https://www.example.com/startalk",
      published: "2026-11-27T08:00:00Z",
      audioUrl: "https://dts.podtrac.com/redirect.mp3/media.example.com/ep2.mp3?token=a&b=2",
      audioLeftOut: false,
      durationSeconds: 3725,
    });
    // The audio (and its tracking redirect) is never fetched.
    expect(requested(spy)).toEqual([PODCAST]);
  });

  it("the canonical form is the typed address in normal form, not a redirect target", async () => {
    const moved = "https://cdn.example.net/startalk.xml";
    mockWeb({ [PODCAST]: status(301, { location: moved }), [moved]: rss(podcastFeed) });
    expect(await resolve("  HTTPS://Feeds.Example.com/startalk#x ")).toMatchObject({ ok: true, canonical: PODCAST });
  });

  it("leaves out an http enclosure, one on a private host, and a video, with the flag", async () => {
    for (const [from, to] of [
      ["https://dts.podtrac.com/redirect.mp3/media.example.com/ep2.mp3?token=a&amp;b=2", "http://media.example.com/ep2.mp3"],
      ["https://dts.podtrac.com/redirect.mp3/media.example.com/ep2.mp3?token=a&amp;b=2", "https://192.168.1.10/ep2.mp3"],
      ["https://dts.podtrac.com/redirect.mp3/media.example.com/ep2.mp3?token=a&amp;b=2", "https://localhost/ep2.mp3"],
      ['type="audio/mpeg" url="https://dts.podtrac.com/redirect.mp3/media.example.com/ep2.mp3', 'type="video/mp4" url="https://media.example.com/ep2.mp4'],
    ] as const) {
      await clearCache();
      mockWeb({ [PODCAST]: rss(podcastFeed.replace(from, to)) });
      const body = await resolve(PODCAST);
      expect(body, to).toMatchObject({ ok: true, title: "Cosmic Queries – Mars Edition", audioLeftOut: true });
      expect(body.audioUrl, to).toBeUndefined();
      vi.restoreAllMocks();
    }
  });

  it("opens only a <link> written as an absolute address: StarTalk's real feed has <link>siriusxm.com</link> on the channel and every item, which is not resolved against the feed's address", async () => {
    // The shape of https://feeds.simplecast.com/4T39_jAj as read on 2026-11-30 (task 250's live check).
    const bare = podcastFeed
      .replace("<link>https://www.example.com/startalk</link>", "<link>siriusxm.com</link>")
      .replace("<guid isPermaLink=\"false\">ep-2</guid>", "<guid isPermaLink=\"false\">ep-2</guid>\n   <link>siriusxm.com</link>");
    mockWeb({ [PODCAST]: rss(bare) });
    const body = await resolve(PODCAST);
    expect(body).toMatchObject({ ok: true, title: "Cosmic Queries – Mars Edition", audioLeftOut: false });
    expect(body.url).toBeUndefined();
    expect(JSON.stringify(body)).not.toContain("feeds.example.com/siriusxm.com");

    // A bare item link falls back to the channel's absolute one.
    await clearCache();
    vi.restoreAllMocks();
    mockWeb({ [PODCAST]: rss(podcastFeed.replace("<guid isPermaLink=\"false\">ep-2</guid>", "<guid isPermaLink=\"false\">ep-2</guid>\n   <link>/episodes/2</link>")) });
    expect(await resolve(PODCAST)).toMatchObject({ ok: true, url: "https://www.example.com/startalk" });
  });

  it("refuses a feed address that is not https, or on a private or local host, without fetching it", async () => {
    const spy = mockWeb({});
    expect(await resolve("http://feeds.example.com/startalk")).toEqual({ ok: false, error: "invalid_url" });
    expect(await resolve("ftp://feeds.example.com/startalk")).toEqual({ ok: false, error: "invalid_url" });
    for (const link of ["https://127.0.0.1/feed", "https://192.168.0.1/feed", "https://[::1]/feed", "https://localhost/feed", "https://router.local/feed", "https://169.254.169.254/latest"]) {
      expect(await resolve(link), link).toEqual({ ok: false, error: "blocked_host" });
    }
    expect(spy).not.toHaveBeenCalled();
  });

  it("refuses a redirect to a private host", async () => {
    const spy = mockWeb({ [PODCAST]: status(302, { location: "https://10.0.0.5/feed" }) });
    expect(await resolve(PODCAST)).toEqual({ ok: false, error: "blocked_host" });
    expect(requested(spy)).toEqual([PODCAST]);
  });

  it("reads a feed larger than its cap by its first items: the newest episode near the top is found, and reading stops at the cap", async () => {
    // A real podcast feed (StarTalk, 5.2 MB) lists the newest episode first.
    const item = (n: number) =>
      `<item><title>Episode ${n}</title><pubDate>${new Date(Date.UTC(2026, 10, 29) - n * 86_400_000).toUTCString()}</pubDate><enclosure type="audio/mpeg" url="https://media.example.com/ep${n}.mp3"/><description>${"Show notes. ".repeat(500)}</description></item>`;
    const head = `<?xml version="1.0"?><rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd"><channel><title>Big Show</title>`;
    const items: string[] = [];
    for (let n = 1; items.join("").length < 3 * 1024 * 1024; n++) items.push(item(n));
    const pieces = [head, ...items, "</channel></rss>"];
    const big = streamed(pieces, "application/rss+xml");
    mockWeb({ [PODCAST]: big.reply });
    const body = await resolve(PODCAST);
    expect(body).toMatchObject({ ok: true, name: "Big Show", title: "Episode 1", audioUrl: "https://media.example.com/ep1.mp3", published: "2026-11-28T00:00:00Z" });
    expect(big.state.cancelled).toBe(true);
    // Each item is about 6 KB: the reading stopped near the cap, far from the 3 MB.
    expect(big.state.pulled).toBeLessThan(PODCAST_READ_BYTES / 6000 + 5);
  });

  it("cuts a large feed at its last whole item even when titles hold letters that grow when lowercased (U+0130)", async () => {
    // Task 251: "İ" lowercases to two characters, so a cut position found in the lowercased text fell mid-tag (not_feed).
    const item = `<item><title>İstanbul İİİİ</title><pubDate>Sat, 28 Nov 2026 00:00:00 GMT</pubDate><enclosure url="https://media.example.com/a.mp3" type="audio/mpeg"/></item>`;
    const body = `<?xml version="1.0"?><rss version="2.0"><channel><title>İİİ Pod</title>${item.repeat(8000)}</channel></rss>`;
    expect(new TextEncoder().encode(body).byteLength).toBeGreaterThan(PODCAST_READ_BYTES);
    mockWeb({ [PODCAST]: rss(body) });
    expect(await resolve(PODCAST)).toMatchObject({ ok: true, name: "İİİ Pod", title: "İstanbul İİİİ", audioUrl: "https://media.example.com/a.mp3" });
  });

  it("refuses a feed whose start holds no whole episode within the cap (too_large), and one that is not RSS (not_feed)", async () => {
    const head = `<?xml version="1.0"?><rss version="2.0"><channel><title>Big Show</title><description>${"x".repeat(PODCAST_READ_BYTES)}</description><item><title>Late</title></item></channel></rss>`;
    mockWeb({ [PODCAST]: rss(head) });
    expect(await resolve(PODCAST)).toEqual({ ok: false, error: "too_large" });
    vi.restoreAllMocks();
    mockWeb({ [PODCAST]: html("<html><body>Not a feed</body></html>") });
    expect(await resolve(PODCAST)).toEqual({ ok: false, error: "not_feed" });
    vi.restoreAllMocks();
    mockWeb({ [PODCAST]: atom(playlistFeed) });
    expect(await resolve(PODCAST)).toEqual({ ok: false, error: "not_feed" });
  });

  it("cleans third-party text as feed titles are cleaned, and caps it", async () => {
    const dirty = podcastFeed
      .replace("<title>StarTalk Radio</title>", `<title>  Star‏Talk\u0007 ‍Radio‮  ${"long ".repeat(60)}</title>`)
      .replace("<![CDATA[Cosmic Queries &ndash; <i>Mars</i> Edition]]>", `Mars &amp; ${"word ".repeat(100)}`);
    mockWeb({ [PODCAST]: rss(dirty) });
    const body = await resolve(PODCAST);
    const name = body.name as string;
    expect(name.startsWith("StarTalk Radio long")).toBe(true);
    expect(name.length).toBeLessThanOrEqual(120);
    expect(name).not.toMatch(/[‏\u0007‍‮]/);
    const title = body.title as string;
    expect(title.startsWith("Mars & word")).toBe(true);
    expect(title.length).toBeLessThanOrEqual(300);
  });

  it("logs only a code, never the link", async () => {
    const logs: string[] = [];
    for (const method of ["log", "info", "warn", "error", "debug"] as const) vi.spyOn(console, method).mockImplementation((...args) => void logs.push(args.join(" ")));
    mockWeb({ [PODCAST]: status(500) });
    expect(await resolve(`${PODCAST}?secret-token=abc123`)).toEqual({ ok: false, error: "fetch_failed" });
    expect(logs.join("\n")).not.toMatch(/feeds\.example|secret-token|abc123/);
    expect(logs).toContain("listen: resolve failed: fetch_failed");
  });
});

describe("POST /v1/listen/feed", () => {
  const links = [
    { kind: "youtube_playlist", canonical: PLAYLIST, opensIn: "youtube_music" },
    { kind: "youtube_channel", canonical: CHANNEL },
    { kind: "podcast", canonical: PODCAST },
  ];

  it("answers one row per link in request order: both plan examples and a podcast's newest episode with its audio", async () => {
    mockWeb({ [PLAYLIST_FEED]: atom(playlistFeed), [REGULAR]: atom(uploadsRegular), [PODCAST]: rss(podcastFeed) });
    const rows = await feed(links);
    expect(rows).toEqual([
      { index: 0, ok: true, name: "lindsay.making", title: "hum@n_3l3m3nts", url: `https://music.youtube.com/playlist?list=${PLAYLIST}` },
      { index: 1, ok: true, name: "The Diary Of A CEO", title: NEWEST_REGULAR, url: `${YT}/watch?v=RegNew00001`, published: "2026-11-27T06:00:00Z", videos: "regular" },
      {
        index: 2,
        ok: true,
        name: "StarTalk Radio",
        title: "Cosmic Queries – Mars Edition",
        url: "https://www.example.com/startalk",
        published: "2026-11-27T08:00:00Z",
        audioUrl: "https://dts.podtrac.com/redirect.mp3/media.example.com/ep2.mp3?token=a&b=2",
        audioLeftOut: false,
        durationSeconds: 3725,
      },
    ]);
    expect(rows.map((row) => `${row.name} - ${row.title}`).slice(0, 2)).toEqual(["lindsay.making - hum@n_3l3m3nts", `The Diary Of A CEO - ${NEWEST_REGULAR}`]);
  });

  it("caches each link's content for 30 minutes under a hash: a second request fetches nothing, and opensIn is applied after the cache", async () => {
    const spy = mockWeb({ [PLAYLIST_FEED]: atom(playlistFeed), [REGULAR]: atom(uploadsRegular), [PODCAST]: rss(podcastFeed) });
    await feed(links);
    expect(spy).toHaveBeenCalledTimes(3);
    const again = await feed([{ kind: "youtube_playlist", canonical: PLAYLIST, opensIn: null }, ...links.slice(1)]);
    expect(spy).toHaveBeenCalledTimes(3);
    expect(again[0]).toMatchObject({ ok: true, url: `${YT}/playlist?list=${PLAYLIST}` });
    const keys = (await env.CACHE.list({ prefix: "listen:" })).keys.map((key) => key.name);
    expect(keys.sort()).toEqual((await Promise.all(links.map((link) => listenCacheKey(link.kind as never, link.canonical)))).sort());
    for (const key of keys) expect(key).toMatch(/^listen:v1:[0-9a-f]{64}$/);
  });

  it("resolve fills the cache, so the feed that follows fetches nothing", async () => {
    const spy = mockWeb({ [PODCAST]: rss(podcastFeed) });
    await resolve(PODCAST);
    expect((await feed([{ kind: "podcast", canonical: PODCAST }]))[0]).toMatchObject({ ok: true, title: "Cosmic Queries – Mars Edition" });
    expect(spy).toHaveBeenCalledTimes(1);
  });

  it("does not cache failures, reads a link sent twice once, and one failing link does not fail the rest", async () => {
    let spy = mockWeb({ [PLAYLIST_FEED]: status(500), [PODCAST]: rss(podcastFeed) });
    const rows = await feed([{ kind: "youtube_playlist", canonical: PLAYLIST }, { kind: "podcast", canonical: PODCAST }, { kind: "podcast", canonical: PODCAST }]);
    expect(rows.map((row) => [row.ok, row.error])).toEqual([[false, "fetch_failed"], [true, undefined], [true, undefined]]);
    expect(requested(spy)).toEqual([PLAYLIST_FEED, PODCAST]);
    vi.restoreAllMocks();
    spy = mockWeb({ [PLAYLIST_FEED]: atom(playlistFeed) });
    expect((await feed([{ kind: "youtube_playlist", canonical: PLAYLIST }]))[0]).toMatchObject({ ok: true });
    expect(requested(spy)).toEqual([PLAYLIST_FEED]);
  });

  it("checks each link against its kind before anything is fetched", async () => {
    const spy = mockWeb({});
    const rows = await feed([
      { kind: "youtube_channel", canonical: PLAYLIST },
      { kind: "youtube_channel", canonical: `${CHANNEL}/../x` },
      { kind: "youtube_playlist", canonical: CHANNEL },
      { kind: "youtube_playlist", canonical: "https://evil.example/" },
      { kind: "podcast", canonical: "http://feeds.example.com/startalk" },
      { kind: "podcast", canonical: "https://10.1.2.3/feed" },
      { kind: "podcast", canonical: CHANNEL },
      // A YouTube address is never fetched as given, whatever kind it is sent as.
      { kind: "podcast", canonical: `https://www.youtube.com/feeds/videos.xml?channel_id=${CHANNEL}` },
      { kind: "podcast", canonical: "https://music.youtube.com/playlist?list=PLx" },
      { kind: "podcast", canonical: "https://youtube.com/@TheDiaryOfACEO/videos" },
      { kind: "podcast", canonical: "https://youtu.be/dQw4w9WgXcQ" },
      { kind: "podcast", canonical: "https://WWW.YouTube.com./x" },
    ]);
    expect(rows.map((row) => row.error)).toEqual([
      "unsupported_link",
      "unsupported_link",
      "unsupported_link",
      "unsupported_link",
      "invalid_url",
      "blocked_host",
      "invalid_url",
      ...Array<string>(5).fill("unsupported_link"),
    ]);
    expect(spy).not.toHaveBeenCalled();
  });

  it("refuses bad bodies with the fixed 400", async () => {
    const tooMany = Array.from({ length: 21 }, () => ({ kind: "youtube_channel", canonical: CHANNEL }));
    for (const body of [{}, { links: [] }, { links: tooMany }, { links: [{ kind: "video", canonical: "x" }] }, { links: [{ kind: "podcast" }] }, { links: [{ kind: "youtube_playlist", canonical: PLAYLIST, opensIn: "spotify" }] }, "not json"]) {
      const response = await postJson("/v1/listen/feed", body);
      expect(response.status, JSON.stringify(body)).toBe(400);
      expect(await response.json()).toEqual({ error: "invalid_request", message: "Send 1 to 20 links, each with kind and canonical" });
    }
    const wrongType = await postJson("/v1/listen/feed", { links: [{ kind: "youtube_channel", canonical: CHANNEL }] }, "text/plain");
    expect(wrongType.status).toBe(400);
    const resolveBad = await postJson("/v1/listen/resolve", {});
    expect(resolveBad.status).toBe(400);
    expect(await resolveBad.json()).toEqual({ error: "invalid_request", message: "Send the link as url" });
  });
});

describe("rate limits: the resolve and feed groups", () => {
  it("answers 429 with Retry-After when the limiter refuses, before any fetch or KV access", async () => {
    const spy = mockWeb({});
    const kv = vi.spyOn(env.CACHE, "get");
    const refuse = { limit: async () => ({ success: false }) };
    const testEnv = { ...env, RATE_LIMIT_RESOLVE: refuse, RATE_LIMIT_FEED: refuse } as unknown as CloudflareBindings;
    for (const [path, body] of [
      ["/v1/listen/resolve", { url: PODCAST }],
      ["/v1/listen/feed", { links: [{ kind: "podcast", canonical: PODCAST }] }],
    ] as const) {
      const response = await app.fetch(
        new Request(`https://example.com${path}`, { method: "POST", headers: { "content-type": "application/json", "cf-connecting-ip": "203.0.113.249" }, body: JSON.stringify(body) }),
        testEnv,
      );
      expect(response.status, path).toBe(429);
      expect(response.headers.get("retry-after")).toBe("60");
      expect(await response.json()).toEqual({ error: "rate_limited", message: "Too many requests from this network; try again in a minute" });
    }
    expect(spy).not.toHaveBeenCalled();
    expect(kv).not.toHaveBeenCalled();
  });
});

describe("helpers", () => {
  it("parseListenLink dispatches by host: a YouTube host is never read as a podcast", () => {
    expect(parseListenLink("https://www.youtube.com/@x.y_z-1")).toEqual({ kind: "youtube_handle", handle: "x.y_z-1" });
    expect(() => parseListenLink("https://youtu.be/feed.xml")).toThrow("unsupported_link");
    expect(() => parseListenLink("https://www.youtube.com/rss.xml")).toThrow("unsupported_link");
    // Not YouTube's host: a podcast address like any other.
    expect(parseListenLink("https://youtube.com.example.org/rss")).toMatchObject({ kind: "podcast" });
    expect(() => parseListenLink("")).toThrow("invalid_url");
  });

  it("parseDuration reads seconds, MM:SS and HH:MM:SS", () => {
    expect(parseDuration("3725")).toBe(3725);
    expect(parseDuration("62:05")).toBe(3725);
    expect(parseDuration("1:02:05")).toBe(3725);
    expect(parseDuration("01:02:05.500")).toBe(3725);
    expect(parseDuration("1:75")).toBeNull();
    expect(parseDuration("soon")).toBeNull();
    expect(parseDuration("999999")).toBeNull();
  });

  it("completeItems keeps whole items and closes the document", () => {
    expect(completeItems("<rss><channel><title>T</title><item>a</item><item>b</ite")).toBe("<rss><channel><title>T</title><item>a</item></channel></rss>");
    expect(() => completeItems("<rss><channel><title>T</title><item>a")).toThrow("too_large");
    // Task 251: the match is on the original text, case-insensitively, so letters that grow when lowercased move nothing.
    expect(completeItems("<rss><channel><title>İİİİİİİİ</title><item><title>a</title></item><item><title>b</title>")).toBe(
      "<rss><channel><title>İİİİİİİİ</title><item><title>a</title></item></channel></rss>",
    );
    expect(completeItems("<rss><channel><item>İ</ITEM><item>b</Item><item>c")).toBe("<rss><channel><item>İ</ITEM><item>b</Item></channel></rss>");
  });

  it("listenText removes joiners the sync rule refuses and keeps emoji sequences", () => {
    expect(listenText("a ‍b")).toBe("a b");
    expect(listenText("family \u{1F468}‍\u{1F469}‍\u{1F467}")).toBe("family \u{1F468}‍\u{1F469}‍\u{1F467}");
  });
});
