import { FeedParseError, parseMediaFeed, type MediaEntry, type MediaFeed } from "./feed-parse.ts";
import { hasNoHiddenCharacters } from "./hidden-characters.ts";
import { SafeFetchError, assertSafeUrl, parseSafeUrl, safeFetch } from "./safe-fetch.ts";
import { FEED_ACCEPT, MAX_FEED_BYTES, MAX_FUTURE_SECONDS, MAX_URL_LENGTH, PAGE_ACCEPT, decodeBody } from "./site-reader.ts";
import { collapseSpace, wellFormed } from "./text.ts";

// Listen (task 249, plans/2026-11-30-listen.md): YouTube channels, YouTube
// playlists and podcast feeds, one row each ("name - title").
//
// A YouTube link is NEVER fetched as pasted. It is parsed, its handle, channel
// ID or playlist ID is checked against a fixed pattern, and the request is
// built here for one fixed origin (YOUTUBE_ORIGIN); a redirect off that
// origin (a consent or sign-in page) is a failure, never followed. Every
// address this file returns for YouTube is built from a checked ID, never
// taken from a feed.
//
// A podcast feed address is user-supplied: it goes through `safeFetch` (https
// only, no private or local hosts, size and time caps, every redirect hop
// checked). The episode's audio address is handed to the phone only when it
// is https and passes the same host check; the Worker never fetches audio.
//
// Names and titles are third-party text: cleaned by the feed-title rules
// (`plainText` / `collapseSpace`, cut on character boundaries) and made to
// pass the sync hidden-character rule, so what resolve answers can be synced
// as it is. A podcast address is never logged or put in an error; KV keys are
// hashes. No AI anywhere here.

export const LISTEN_KINDS = ["youtube_channel", "youtube_playlist", "podcast"] as const;
export type ListenKind = (typeof LISTEN_KINDS)[number];

/** Where a YouTube playlist opens on the phone. */
export const OPENS_IN = ["youtube", "youtube_music"] as const;
export type OpensIn = (typeof OPENS_IN)[number];

export const LISTEN_ERRORS = ["invalid_url", "blocked_host", "unsupported_link", "not_found", "fetch_failed", "timeout", "too_large", "not_feed"] as const;
export type ListenErrorCode = (typeof LISTEN_ERRORS)[number];

/** Which list a channel's newest video came from. */
export type VideoList = "regular" | "all";

export class ListenFailure extends Error {
  readonly code: ListenErrorCode;
  constructor(code: ListenErrorCode) {
    super(code);
    this.code = code;
  }
}

/** The fixed code for anything thrown while reading a link. Never the error's own text. */
export function listenErrorCode(error: unknown): ListenErrorCode {
  if (error instanceof ListenFailure) return error.code;
  if (error instanceof FeedParseError) return "not_feed";
  if (error instanceof SafeFetchError) {
    switch (error.code) {
      case "invalid_url":
      case "blocked_host":
      case "timeout":
      case "too_large":
        return error.code;
      case "http_status":
        return error.status === 404 || error.status === 410 ? "not_found" : "fetch_failed";
      default:
        return "fetch_failed";
    }
  }
  return "fetch_failed";
}

// ---------------------------------------------------------------------------
// Links

/** A channel ID: `UC` and 22 URL-safe characters. */
export const CHANNEL_ID = /^UC[A-Za-z0-9_-]{22}$/;
/**
 * A playlist ID: 2 to 64 URL-safe characters, not starting with `UC` (a
 * channel's prefix), so a channel ID and a playlist ID are never the same
 * string. Real ones are `PL` + 16 or 32, `UU`/`UULF` + 22, `OLAK5uy_` + 33.
 */
export const PLAYLIST_ID = /^(?!UC)[A-Za-z0-9_-]{2,64}$/;
/**
 * A handle without its `@`: 3 to 30 ASCII letters, digits, `.`, `_` or `-`.
 * Conservative: YouTube also allows handles in other scripts, which are
 * refused (`unsupported_link`) until they can be checked against real pages.
 */
export const HANDLE = /^[A-Za-z0-9._-]{3,30}$/;
/** A video ID: 11 URL-safe characters. */
export const VIDEO_ID = /^[A-Za-z0-9_-]{11}$/;

/** The hosts a pasted YouTube link may name. */
const YOUTUBE_HOSTS = new Set(["youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com"]);
/** Anything on these is YouTube's, whatever its form: it is read as YouTube or refused, never fetched as pasted. */
const isYouTubeFamily = (host: string) =>
  host === "youtube.com" || host.endsWith(".youtube.com") || host === "youtu.be" || host.endsWith(".youtu.be") || host === "youtube-nocookie.com" || host.endsWith(".youtube-nocookie.com");

/** A pasted link, read. A handle still has to be turned into its channel ID. */
export type ParsedLink =
  | { kind: "youtube_channel"; channelId: string }
  | { kind: "youtube_handle"; handle: string }
  | { kind: "youtube_playlist"; playlistId: string; opensIn: OpensIn }
  | { kind: "podcast"; url: URL };

/**
 * Reads a pasted link. YouTube (www., m., music. or bare youtube.com, http or
 * https, with or without the scheme): `/@handle[/...]`, `/channel/UC...[/...]`,
 * `/playlist?list=...`. Anything else on a YouTube host (a video, `youtu.be`,
 * `/c/`, `/user/`) is `unsupported_link`. Any other host is a podcast feed,
 * checked as a user-supplied address (https only). Throws `ListenFailure`.
 */
export function parseListenLink(input: string): ParsedLink {
  const trimmed = input.trim();
  if (trimmed === "" || trimmed.length > MAX_URL_LENGTH) throw new ListenFailure("invalid_url");
  const withScheme = /^[A-Za-z][A-Za-z0-9+.-]*:/.test(trimmed) ? trimmed : `https://${trimmed}`;
  let url: URL;
  try {
    url = new URL(withScheme);
  } catch {
    throw new ListenFailure("invalid_url");
  }
  const host = url.hostname.toLowerCase().replace(/\.+$/, "");
  if (isYouTubeFamily(host)) {
    if (url.protocol !== "https:" && url.protocol !== "http:") throw new ListenFailure("invalid_url");
    if (!YOUTUBE_HOSTS.has(host) || url.username !== "" || url.password !== "" || url.port !== "") throw new ListenFailure("unsupported_link");
    const segments = url.pathname.split("/").filter((segment) => segment !== "");
    const first = segments[0] ?? "";
    if (first === "playlist" && segments.length === 1) {
      const list = url.searchParams.get("list") ?? "";
      if (!PLAYLIST_ID.test(list)) throw new ListenFailure("unsupported_link");
      return { kind: "youtube_playlist", playlistId: list, opensIn: host === "music.youtube.com" ? "youtube_music" : "youtube" };
    }
    if (first.startsWith("@")) {
      let handle: string;
      try {
        handle = decodeURIComponent(first.slice(1));
      } catch {
        throw new ListenFailure("unsupported_link");
      }
      if (!HANDLE.test(handle)) throw new ListenFailure("unsupported_link");
      return { kind: "youtube_handle", handle };
    }
    if (first === "channel" && CHANNEL_ID.test(segments[1] ?? "")) return { kind: "youtube_channel", channelId: segments[1] as string };
    throw new ListenFailure("unsupported_link");
  }
  try {
    return { kind: "podcast", url: parseSafeUrl(withScheme) };
  } catch (error) {
    throw new ListenFailure(listenErrorCode(error));
  }
}

/** A stored link, as resolve answered it and the phone sends it back. */
export type ListenLink = { kind: ListenKind; canonical: string; opensIn: OpensIn | null };

/**
 * Checks a stored link's canonical form against its kind and returns what is
 * read: the channel ID, the playlist ID or the checked feed address. Throws
 * `ListenFailure` (`unsupported_link` for a YouTube ID of the wrong shape;
 * `invalid_url` or `blocked_host` for a feed address).
 */
export type CheckedLink = { kind: "youtube_channel"; id: string } | { kind: "youtube_playlist"; id: string } | { kind: "podcast"; url: URL };

export function checkedLink(kind: ListenKind, canonical: string): CheckedLink {
  if (kind === "youtube_channel") {
    if (!CHANNEL_ID.test(canonical)) throw new ListenFailure("unsupported_link");
    return { kind, id: canonical };
  }
  if (kind === "youtube_playlist") {
    if (!PLAYLIST_ID.test(canonical)) throw new ListenFailure("unsupported_link");
    return { kind, id: canonical };
  }
  if (canonical.length > MAX_URL_LENGTH) throw new ListenFailure("invalid_url");
  let url: URL;
  try {
    url = parseSafeUrl(canonical);
  } catch (error) {
    throw new ListenFailure(listenErrorCode(error));
  }
  // A YouTube address sent as a podcast would be fetched as given: refused,
  // as parseListenLink refuses one it cannot read as a channel or playlist.
  if (isYouTubeFamily(url.hostname.toLowerCase().replace(/\.+$/, ""))) throw new ListenFailure("unsupported_link");
  return { kind, url };
}

// ---------------------------------------------------------------------------
// YouTube: one fixed origin, addresses built from checked IDs

export const YOUTUBE_ORIGIN = "https://www.youtube.com";
/**
 * The channel page (`/@handle/videos`) is about 1.4 MB (2026-11-30). It is
 * read as a stream and the reading stops at the channel ID; this is the most
 * read before giving up. Only for this fixed origin: user-supplied addresses
 * keep their own caps.
 */
export const CHANNEL_PAGE_MAX_BYTES = 3 * 1024 * 1024;
/** Same-origin redirects followed (a handle's letter case, a trailing slash). */
const YOUTUBE_MAX_REDIRECTS = 2;
const REDIRECTS = new Set([301, 302, 303, 307, 308]);
/** Characters kept from the end of one piece of the page to the next, so a marker split between pieces is still found. */
const SCAN_OVERLAP = 128;
/**
 * The channel's own ID on its page, as checked on 2026-11-30: the RSS link
 * (`feeds/videos.xml?channel_id=UC...`) and `"externalId":"UC..."` in the
 * page's data. Never a bare `UC...`: the page names other channels too. A
 * character must follow the 24, so a marker cut at the end of a piece waits
 * for the next piece.
 */
const CHANNEL_MARKER = /(?:channel_id=|"externalId":")(UC[A-Za-z0-9_-]{22})(?=[^A-Za-z0-9_-])/;

/** The `/feeds/videos.xml` address of a channel or a playlist. Exported for the tests. */
export const youtubeFeedPath = (query: "channel_id" | "playlist_id", id: string) => `/feeds/videos.xml?${query}=${id}`;

type Deadline = { signal: AbortSignal; before: <T>(work: Promise<T>) => Promise<T>; done: () => void };

function deadline(timeoutMs: number): Deadline {
  const controller = new AbortController();
  let timer: ReturnType<typeof setTimeout> | undefined;
  const expired = new Promise<never>((_resolve, reject) => {
    timer = setTimeout(() => {
      reject(new ListenFailure("timeout"));
      controller.abort();
    }, timeoutMs);
  });
  expired.catch(() => {});
  return {
    signal: controller.signal,
    before: async <T>(work: Promise<T>) => {
      try {
        return await Promise.race([work, expired]);
      } catch (error) {
        if (error instanceof ListenFailure) throw error;
        throw new ListenFailure(controller.signal.aborted ? "timeout" : "fetch_failed");
      }
    },
    done: () => clearTimeout(timer),
  };
}

/**
 * GETs `path` on YOUTUBE_ORIGIN. Redirects are followed by hand only while
 * they stay on that origin; one elsewhere (consent.youtube.com, a sign-in or
 * "unusual traffic" page) is `fetch_failed`. 404 and 410 are `not_found`,
 * any other non-2xx `fetch_failed`.
 */
async function openYouTube(path: string, accept: string, clock: Deadline): Promise<Response> {
  let url = new URL(path, YOUTUBE_ORIGIN);
  for (let redirects = 0; ; redirects++) {
    const response = await clock.before(
      fetch(url.href, { method: "GET", redirect: "manual", headers: { "user-agent": "SeasignBot/1.0", accept }, signal: clock.signal }),
    );
    if (REDIRECTS.has(response.status)) {
      void response.body?.cancel().catch(() => {});
      const location = response.headers.get("location");
      let next: URL | null = null;
      try {
        next = location ? new URL(location, url) : null;
      } catch {
        next = null;
      }
      // The origin ignores credentials, so a username or password is refused on its own (task 251).
      if (!next || next.origin !== YOUTUBE_ORIGIN || next.username !== "" || next.password !== "" || redirects >= YOUTUBE_MAX_REDIRECTS) {
        throw new ListenFailure("fetch_failed");
      }
      url = next;
      continue;
    }
    if (!response.ok) {
      void response.body?.cancel().catch(() => {});
      throw new ListenFailure(response.status === 404 || response.status === 410 ? "not_found" : "fetch_failed");
    }
    return response;
  }
}

/** Reads a whole YouTube answer up to `maxBytes` (counted while reading). */
async function readYouTube(path: string, accept: string, maxBytes: number, timeoutMs: number): Promise<{ body: Uint8Array; contentType: string | null }> {
  const clock = deadline(timeoutMs);
  try {
    const response = await openYouTube(path, accept, clock);
    const declared = Number(response.headers.get("content-length"));
    if (Number.isFinite(declared) && declared > maxBytes) {
      void response.body?.cancel().catch(() => {});
      throw new ListenFailure("too_large");
    }
    const chunks: Uint8Array[] = [];
    let total = 0;
    if (response.body) {
      const reader = response.body.getReader();
      try {
        for (;;) {
          const { done, value } = await clock.before(reader.read());
          if (done) break;
          total += value.byteLength;
          if (total > maxBytes) throw new ListenFailure("too_large");
          chunks.push(value);
        }
      } catch (error) {
        void reader.cancel().catch(() => {});
        throw error;
      }
    }
    const body = new Uint8Array(total);
    let offset = 0;
    for (const chunk of chunks) {
      body.set(chunk, offset);
      offset += chunk.byteLength;
    }
    return { body, contentType: response.headers.get("content-type") };
  } finally {
    clock.done();
  }
}

/**
 * The channel ID a handle's page names, read as a stream: reading stops (and
 * the rest of the page is cancelled) at the first CHANNEL_MARKER. Only a
 * window of SCAN_OVERLAP characters is kept between pieces. No marker within
 * CHANNEL_PAGE_MAX_BYTES (or before the page ends) is `not_found`.
 */
export async function channelIdForHandle(handle: string, timeoutMs: number): Promise<string> {
  if (!HANDLE.test(handle)) throw new ListenFailure("unsupported_link");
  const clock = deadline(timeoutMs);
  try {
    const response = await openYouTube(`/@${encodeURIComponent(handle)}/videos`, PAGE_ACCEPT, clock);
    if (!response.body) throw new ListenFailure("not_found");
    const reader = response.body.getReader();
    const decoder = new TextDecoder();
    let carried = "";
    let total = 0;
    try {
      for (;;) {
        const { done, value } = await clock.before(reader.read());
        if (done) break;
        total += value.byteLength;
        if (total > CHANNEL_PAGE_MAX_BYTES) throw new ListenFailure("not_found");
        const text = carried + decoder.decode(value, { stream: true });
        const id = CHANNEL_MARKER.exec(text)?.[1];
        if (id) {
          void reader.cancel().catch(() => {});
          return id;
        }
        carried = text.slice(-SCAN_OVERLAP);
      }
    } catch (error) {
      void reader.cancel().catch(() => {});
      throw error;
    }
    throw new ListenFailure("not_found");
  } finally {
    clock.done();
  }
}

async function youtubeFeed(path: string, timeoutMs: number): Promise<MediaFeed> {
  const { body, contentType } = await readYouTube(path, FEED_ACCEPT, MAX_FEED_BYTES, timeoutMs);
  const feed = parseMediaFeed(decodeBody(body, contentType), new URL(path, YOUTUBE_ORIGIN));
  if (feed.format !== "atom") throw new FeedParseError();
  return feed;
}

// ---------------------------------------------------------------------------
// What is read for a link, and cached

/** What is read for a link: cached for LISTEN_TTL. Addresses to open are built from it after the cache (`openUrl`). */
export type ListenContent = {
  /** The channel's name, the playlist owner's, or the podcast's title. */
  name: string;
  /** The newest regular video, the playlist's name, or the newest episode; null when there is none. */
  title: string | null;
  /** Unix seconds of the newest video or episode. */
  published: number | null;
  /** Channel: the newest video's checked ID. */
  videoId?: string | null;
  /** Channel: `regular` (the UULF list: no Shorts, no live streams) or `all` (the channel feed, Shorts included: the UULF list failed or was empty). */
  videos?: VideoList;
  /** Podcast: the newest episode's page, or the podcast's, checked. */
  pageUrl?: string | null;
  /** Podcast: the newest episode's https audio address. */
  audioUrl?: string | null;
  /** Podcast: the newest episode has an enclosure that was left out (not https, not a public host, not audio). */
  audioLeftOut?: boolean;
  durationSeconds?: number | null;
};

export const LISTEN_TTL = 60 * 30;
const CACHE_VERSION = 1;

async function sha256Hex(text: string): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(text));
  return [...new Uint8Array(digest)].map((byte) => byte.toString(16).padStart(2, "0")).join("");
}

/** KV key of a link's content: a hash of the kind and the canonical form (a feed address is never in a key). Exported for the tests. */
export const listenCacheKey = async (kind: ListenKind, canonical: string) => `listen:v1:${await sha256Hex(JSON.stringify([kind, canonical]))}`;

export const cacheValue = (content: ListenContent) => JSON.stringify({ version: CACHE_VERSION, content });

/** Cached content, when the value has the expected shape. */
export function asCachedContent(value: unknown): ListenContent | null {
  const stored = value as { version?: unknown; content?: Partial<ListenContent> } | null;
  const content = stored?.version === CACHE_VERSION ? stored.content : undefined;
  return content && typeof content.name === "string" && (content.title === null || typeof content.title === "string") ? (content as ListenContent) : null;
}

/**
 * Third-party text made safe to show and to sync: the feed-title cleaning
 * has already run (control and direction characters gone, space collapsed,
 * cut on character boundaries); here a joiner or other format character
 * the sync hidden-character rule refuses (one after a space, at the start)
 * is removed too, so a name resolve answers can be pushed to sync as it is.
 */
export function listenText(text: string): string {
  const clean = wellFormed(text);
  if (hasNoHiddenCharacters(clean, { lineBreaks: false, directionMarks: false })) return clean;
  return collapseSpace(clean.replace(/[\p{Cf}\p{Cc}\p{Cs}\p{Zl}\p{Zp}]/gu, ""));
}

/** The entry with the latest believable date; undated entries count as older than any dated one, and feed order breaks ties. */
function newest(entries: MediaEntry[], now: number): MediaEntry | null {
  let best: MediaEntry | null = null;
  let bestTime = -Infinity;
  for (const entry of entries) {
    const time = entry.published !== null && entry.published <= now + MAX_FUTURE_SECONDS ? entry.published : -Infinity;
    if (best === null || time > bestTime) {
      best = entry;
      bestTime = time;
    }
  }
  return best;
}

const believable = (published: number | null, now: number) => (published !== null && published <= now + MAX_FUTURE_SECONDS ? Math.min(published, now) : null);

/**
 * A channel: its newest regular video from the UULF list (the channel ID
 * with `UC` replaced by `UULF`; not documented by YouTube, checked on
 * 2026-11-30), else from the channel feed (Shorts included) when that list
 * fails or is empty. The name is the feeds' `<author><name>`, the same in both.
 */
export async function readChannel(channelId: string, timeoutMs: number, now: number): Promise<ListenContent> {
  const started = performance.now();
  const left = () => timeoutMs - (performance.now() - started);
  let feed: MediaFeed | null = null;
  let videos: VideoList = "regular";
  try {
    // At most half the time, so a list that hangs still leaves time for the fallback.
    const regular = await youtubeFeed(youtubeFeedPath("playlist_id", `UULF${channelId.slice(2)}`), timeoutMs / 2);
    if (regular.entries.some((entry) => entry.videoId !== null)) feed = regular;
  } catch {
    // Fall back to the channel feed.
  }
  if (!feed) {
    if (left() < 250) throw new ListenFailure("timeout");
    feed = await youtubeFeed(youtubeFeedPath("channel_id", channelId), left());
    videos = "all";
  }
  const video = newest(
    feed.entries.filter((entry) => entry.videoId !== null && VIDEO_ID.test(entry.videoId)),
    now,
  );
  return {
    name: listenText(feed.author ?? feed.title ?? channelId),
    title: video && video.title !== "" ? listenText(video.title) : null,
    published: video ? believable(video.published, now) : null,
    videoId: video?.videoId ?? null,
    videos,
  };
}

/** A playlist: "owner - playlist name" from its feed. */
export async function readPlaylist(playlistId: string, timeoutMs: number): Promise<ListenContent> {
  const feed = await youtubeFeed(youtubeFeedPath("playlist_id", playlistId), timeoutMs);
  const name = feed.author ?? feed.title ?? playlistId;
  return { name: listenText(name), title: feed.author !== null && feed.title !== null ? listenText(feed.title) : null, published: null };
}

/** An https audio address on a public host, at most MAX_URL_LENGTH, resolved against the feed's address; else null. */
function audioAddress(raw: string, base: URL): string | null {
  let url: URL;
  try {
    url = new URL(raw.trim(), base);
  } catch {
    return null;
  }
  try {
    assertSafeUrl(url);
  } catch {
    return null;
  }
  return url.href.length <= MAX_URL_LENGTH ? url.href : null;
}

/**
 * Bytes of a podcast feed that are read. Real feeds are large (the user's
 * starter, StarTalk, was 5.2 MB on 2026-11-30, newest episode first), so only
 * the start is read: the channel's title and the first items. Half of the
 * feed parser's 1 MB, so the parse stays well inside its measured limits.
 */
export const PODCAST_READ_BYTES = 512 * 1024;

const ITEM_END = /<\/item>/gi;
const ITEM_END_LENGTH = "</item>".length;

/**
 * The start of a feed that was cut at PODCAST_READ_BYTES, made whole: cut
 * after its last complete `</item>` and closed with `</channel></rss>`. A cut
 * that holds no complete item (a channel header longer than the cap) is
 * `too_large`. A text that is not a plain RSS document after this fails the
 * shape check or the parse (`not_feed`), as any other feed would.
 */
export function completeItems(text: string): string {
  // Matched case-insensitively on the text itself: lowercasing first can make
  // it longer (U+0130 becomes two characters), which moved the cut (task 251).
  let end = -1;
  for (const match of text.matchAll(ITEM_END)) end = match.index;
  if (end < 0) throw new ListenFailure("too_large");
  return `${text.slice(0, end + ITEM_END_LENGTH)}</channel></rss>`;
}

/**
 * A podcast: its title and its newest episode by publication time among the
 * episodes read (the first PODCAST_READ_BYTES of the feed), with the
 * episode's https audio address as the feed gives it (never followed or
 * fetched here; tracking redirects are the player's business).
 */
export async function readPodcast(feedUrl: URL, timeoutMs: number, now: number): Promise<ListenContent> {
  const response = await safeFetch(feedUrl, { timeoutMs, maxBytes: PODCAST_READ_BYTES, accept: FEED_ACCEPT, truncate: true });
  const text = decodeBody(response.body, response.headers.get("content-type"));
  const feed = parseMediaFeed(response.truncated ? completeItems(text) : text, response.url);
  if (feed.format !== "rss") throw new FeedParseError();
  const episode = newest(feed.entries, now);
  let audioUrl: string | null = null;
  let audioLeftOut = false;
  if (episode?.enclosureUrl) {
    const type = episode.enclosureType;
    audioUrl = type === null || type === "" || type.startsWith("audio/") ? audioAddress(episode.enclosureUrl, response.url) : null;
    audioLeftOut = audioUrl === null;
  }
  return {
    name: listenText(feed.title ?? feed.author ?? feedUrl.hostname.replace(/^www\./, "")),
    title: episode && episode.title !== "" ? listenText(episode.title) : null,
    published: episode ? believable(episode.published, now) : null,
    pageUrl: episode?.link ?? feed.link,
    audioUrl,
    audioLeftOut,
    durationSeconds: episode?.durationSeconds ?? null,
  };
}

/** Reads one stored link. Throws `ListenFailure`, `SafeFetchError` or `FeedParseError`. */
export async function readLink(link: CheckedLink, timeoutMs: number, now: number): Promise<ListenContent> {
  if (link.kind === "youtube_channel") return readChannel(link.id, timeoutMs, now);
  if (link.kind === "youtube_playlist") return readPlaylist(link.id, timeoutMs);
  return readPodcast(link.url, timeoutMs, now);
}

// ---------------------------------------------------------------------------
// The row

const instantOf = (seconds: number) => new Date(seconds * 1000).toISOString().replace(/\.\d{3}Z$/, "Z");

/** What the phone opens for a row: built from checked IDs for YouTube, the checked page for a podcast. */
export function openUrl(kind: ListenKind, canonical: string, opensIn: OpensIn | null, content: ListenContent): string | null {
  if (kind === "youtube_channel") {
    return content.videoId && VIDEO_ID.test(content.videoId) ? `${YOUTUBE_ORIGIN}/watch?v=${content.videoId}` : `${YOUTUBE_ORIGIN}/channel/${canonical}`;
  }
  if (kind === "youtube_playlist") {
    return `${opensIn === "youtube_music" ? "https://music.youtube.com" : YOUTUBE_ORIGIN}/playlist?list=${canonical}`;
  }
  return content.pageUrl ?? null;
}

/** The row's fields as the API answers them (resolve and feed). */
export function rowFields(kind: ListenKind, canonical: string, opensIn: OpensIn | null, content: ListenContent) {
  const url = openUrl(kind, canonical, opensIn, content);
  return {
    name: wellFormed(content.name),
    ...(content.title !== null ? { title: wellFormed(content.title) } : {}),
    ...(url !== null ? { url } : {}),
    ...(content.published !== null ? { published: instantOf(content.published) } : {}),
    ...(kind === "youtube_channel" && content.videos ? { videos: content.videos } : {}),
    ...(kind === "podcast"
      ? {
          ...(content.audioUrl ? { audioUrl: content.audioUrl } : {}),
          audioLeftOut: content.audioLeftOut === true,
          ...(typeof content.durationSeconds === "number" ? { durationSeconds: content.durationSeconds } : {}),
        }
      : {}),
  };
}

