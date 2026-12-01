import { OpenAPIHono, createRoute, z } from "@hono/zod-openapi";
import { HTTPException } from "hono/http-exception";
import {
  LISTEN_ERRORS,
  LISTEN_KINDS,
  LISTEN_TTL,
  ListenFailure,
  OPENS_IN,
  asCachedContent,
  cacheValue,
  channelIdForHandle,
  checkedLink,
  listenCacheKey,
  listenErrorCode,
  parseListenLink,
  readLink,
  rowFields,
  type CheckedLink,
  type ListenContent,
  type ListenErrorCode,
  type ListenKind,
  type OpensIn,
} from "../lib/listen.ts";
import { retryAfterHeader } from "../lib/rate-limit.ts";
import { isJsonContentType } from "../lib/site-reader.ts";

// Listen (task 249, plans/2026-11-30-listen.md): POST /v1/listen/resolve and
// POST /v1/listen/feed, open routes like /v1/sites/resolve and /v1/feed (no
// account; per-address limits in app.ts, the resolve and feed groups). What
// is read and how is in src/lib/listen.ts. A pasted link and a podcast
// address are never logged and never put in an error: log lines carry the
// index and a code. No AI anywhere here.

/** Links per feed request: the most an account can sync. */
export const MAX_LINKS = 20;
/** Links fetched at the same time. */
const CONCURRENCY = 6;
/** Time for one link: every fetch it needs (a channel may need two) and their bodies. */
const LINK_TIMEOUT_MS = 6000;
/** Time for all the fetching of one feed request. A link not started by then is `timeout`. */
const REQUEST_BUDGET_MS = 20_000;
const MIN_LINK_MS = 500;
/** Resolve: time for the channel page, and then for the feeds. */
const PAGE_TIMEOUT_MS = 8000;
const RESOLVE_FEED_TIMEOUT_MS = 8000;

// ───────────────────────── schemas ─────────────────────────

const KIND_DESCRIPTION =
  "youtube_channel (canonical: the channel ID, UC and 22 characters), youtube_playlist (canonical: the playlist ID), podcast (canonical: the feed's https address in normal form)";
const ERROR_DESCRIPTION =
  "Why the link could not be read: invalid_url (not an address, or a podcast address that is not https), blocked_host (a private or local address), unsupported_link (a YouTube address that is not a channel, a handle or a playlist: a video, youtu.be, /c/ or /user/ links, a handle in other than ASCII letters, digits, '.', '_' or '-', or an ID of the wrong shape), not_found (YouTube or the host says there is no such channel, handle, playlist or feed; or a handle's page did not name its channel), fetch_failed (unreachable, an error status, or YouTube sent a consent or sign-in page), timeout, too_large (a feed over 1 MB), not_feed (the address did not return a feed of the expected kind: Atom from YouTube, RSS for a podcast)";

const rowShape = {
  name: z.string().optional().openapi({
    description: "Present when ok: the channel's name, the playlist owner's name, or the podcast's title (plain text, at most 120 UTF-16 units). Show as \"name - title\"",
    example: "The Diary Of A CEO",
  }),
  title: z.string().optional().openapi({
    description: "The channel's newest regular video, the playlist's name, or the podcast's newest episode (plain text, at most 300 UTF-16 units); absent when there is none",
    example: "The Sleep Expert: Do Not Use Melatonin",
  }),
  url: z.string().optional().openapi({
    description:
      "What a tap opens: the newest video (https://www.youtube.com/watch?v=...; the channel page when there is no video), the playlist (www.youtube.com or music.youtube.com by opensIn), or for a podcast the newest episode's page (else the podcast's); absent when there is none",
    example: "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
  }),
  published: z.string().optional().openapi({
    format: "date-time",
    description: "When the newest video or episode was published, UTC at second precision; absent when unknown (and for a playlist)",
    example: "2026-11-29T18:00:00Z",
  }),
  videos: z.enum(["regular", "all"]).optional().openapi({
    description:
      "Channel only: where the newest video came from. regular: the channel's list of regular videos (no Shorts, no live streams). all: that list failed or was empty, so the channel's feed of every upload was used, and the newest video may be a Short",
  }),
  audioUrl: z.string().optional().openapi({
    description: "Podcast only: the newest episode's audio, an https address on a public host; play it in the app. Absent when the episode has no usable audio",
    example: "https://media.example.com/episodes/42.mp3",
  }),
  audioLeftOut: z.boolean().optional().openapi({
    description: "Podcast only: true when the newest episode has audio that was left out (not https, a private or local host, or not audio). Open url instead",
  }),
  durationSeconds: z.number().int().optional().openapi({ description: "Podcast only: the newest episode's length in seconds, when the feed gives it", example: 3725 }),
};

const ListenResolveRequestSchema = z
  .object({
    url: z.string().openapi({
      description:
        "The link as pasted: a YouTube channel (youtube.com/@handle, /@handle/videos, /channel/UC...), a YouTube or YouTube Music playlist (youtube.com or music.youtube.com /playlist?list=...), or a podcast's RSS feed (https). www., m. and music. hosts, with or without https://",
      example: "https://www.youtube.com/@TheDiaryOfACEO/videos",
    }),
  })
  .openapi("ListenResolveRequest");

const ListenResolveSchema = z
  .object({
    ok: z.boolean().openapi({ description: "True when the link was read; the other fields are present only then, error only otherwise" }),
    error: z.enum(LISTEN_ERRORS).optional().openapi({ description: ERROR_DESCRIPTION }),
    kind: z.enum(LISTEN_KINDS).optional().openapi({ description: KIND_DESCRIPTION }),
    canonical: z.string().optional().openapi({
      description: "Store this with kind (and opensIn), send it to /v1/listen/feed and sync it; the sync row's id is the UUIDv5 of it. A handle is answered as its channel ID",
      example: "UCGq-a57w-aPwyi3pW7XLiHw",
    }),
    opensIn: z.enum(OPENS_IN).optional().openapi({
      description: "Playlist only: youtube_music when the link was a music.youtube.com one, else youtube. Store it with the link",
    }),
    ...rowShape,
  })
  .openapi("ListenResolve");

const ListenLinkSchema = z
  .object({
    kind: z.enum(LISTEN_KINDS).openapi({ description: KIND_DESCRIPTION }),
    canonical: z.string().max(2048).openapi({ description: "As /v1/listen/resolve answered it", example: "UCGq-a57w-aPwyi3pW7XLiHw" }),
    // A nullable string checked against the set, not a nullable enum: that is not a shape the Swift generator is known to take.
    opensIn: z
      .string()
      .nullable()
      .optional()
      .refine((value) => value === undefined || value === null || (OPENS_IN as readonly string[]).includes(value))
      .openapi({ description: "Playlist only: youtube or youtube_music, as resolve answered it (as the sync row holds it); null or left out means youtube. Any other value is the 400" }),
  })
  .openapi("ListenLink");

const ListenFeedRequestSchema = z
  .object({
    links: z.array(ListenLinkSchema).min(1).max(MAX_LINKS).openapi({ description: `The links the person listens to, 1 to ${MAX_LINKS}` }),
  })
  .openapi("ListenFeedRequest");

const ListenRowSchema = z
  .object({
    index: z.number().int().openapi({ description: "Index of the link in the request", example: 0 }),
    ok: z.boolean().openapi({ description: "True when the link was read" }),
    error: z.enum(LISTEN_ERRORS).optional().openapi({ description: ERROR_DESCRIPTION }),
    ...rowShape,
  })
  .openapi("ListenRow");

const ListenFeedSchema = z
  .object({ rows: z.array(ListenRowSchema).openapi({ description: "One per link, in request order. One failing link does not fail the rest" }) })
  .openapi("ListenFeed");

const ErrorSchema = z
  .object({
    error: z.enum(["invalid_request", "rate_limited", "internal_error"]).openapi({ description: "Machine-readable reason" }),
    message: z.string().openapi({ description: "Human-readable explanation" }),
  })
  .openapi("ListenError");

const commonResponses = (badRequest: string) => ({
  400: { description: badRequest, content: { "application/json": { schema: ErrorSchema } } },
  429: {
    description: "rate_limited: too many requests from this network; wait Retry-After seconds",
    headers: retryAfterHeader(true),
    content: { "application/json": { schema: ErrorSchema } },
  },
  500: { description: "Something went wrong in the API; the body says nothing more", content: { "application/json": { schema: ErrorSchema } } },
});

const postListenResolve = createRoute({
  method: "post",
  path: "/v1/listen/resolve",
  operationId: "postListenResolve",
  summary: "What a pasted YouTube or podcast link is, its canonical form, and its row now",
  request: { body: { required: true, content: { "application/json": { schema: ListenResolveRequestSchema } } } },
  responses: {
    200: { description: "The link's kind, canonical form and row, or why it could not be read", content: { "application/json": { schema: ListenResolveSchema } } },
    ...commonResponses("The body is not JSON, is not sent as application/json, or has no url string"),
  },
});

const postListenFeed = createRoute({
  method: "post",
  path: "/v1/listen/feed",
  operationId: "postListenFeed",
  summary: "One row per listen link: the newest video, the playlist's name, or the newest episode with its audio",
  request: { body: { required: true, content: { "application/json": { schema: ListenFeedRequestSchema } } } },
  responses: {
    200: { description: "One row per link, in request order", content: { "application/json": { schema: ListenFeedSchema } } },
    ...commonResponses(`The body is not JSON or is not sent as application/json, has no links or more than ${MAX_LINKS}, or a link without kind and canonical`),
  },
});

// ───────────────────────── the app ─────────────────────────

const RESOLVE_INVALID = { error: "invalid_request" as const, message: "Send the link as url" };
const FEED_INVALID = { error: "invalid_request" as const, message: `Send 1 to ${MAX_LINKS} links, each with kind and canonical` };

export const listen = new OpenAPIHono<{ Bindings: CloudflareBindings }>({
  // A fixed message: the validator's own report could quote the body.
  defaultHook: (result, c) => {
    if (!result.success) return c.json(c.req.path === "/v1/listen/feed" ? FEED_INVALID : RESOLVE_INVALID, 400);
  },
});

listen.onError((error, c) => {
  if (error instanceof HTTPException && (error.status === 400 || error.status === 415)) {
    return c.json(c.req.path === "/v1/listen/feed" ? FEED_INVALID : RESOLVE_INVALID, 400);
  }
  console.error("listen: unexpected error");
  return c.json({ error: "internal_error" as const, message: "Something went wrong" }, 500);
});

/** Writes a link's content to the cache; a failed write only costs the next request a fetch. */
async function remember(cache: KVNamespace, key: string, content: ListenContent): Promise<void> {
  try {
    await cache.put(key, cacheValue(content), { expirationTtl: LISTEN_TTL });
  } catch {
    console.warn("listen: cache write failed");
  }
}

listen.openapi(postListenResolve, async (c) => {
  if (!isJsonContentType(c.req.header("content-type"))) return c.json(RESOLVE_INVALID, 400);
  const body = c.req.valid("json") as Partial<z.infer<typeof ListenResolveRequestSchema>> | undefined;
  if (!body || typeof body.url !== "string") return c.json(RESOLVE_INVALID, 400);
  const now = Math.floor(Date.now() / 1000);

  try {
    const parsed = parseListenLink(body.url);
    let kind: ListenKind;
    let canonical: string;
    let opensIn: OpensIn | null = null;
    if (parsed.kind === "youtube_handle") {
      kind = "youtube_channel";
      canonical = await channelIdForHandle(parsed.handle, PAGE_TIMEOUT_MS);
    } else if (parsed.kind === "youtube_channel") {
      kind = parsed.kind;
      canonical = parsed.channelId;
    } else if (parsed.kind === "youtube_playlist") {
      kind = parsed.kind;
      canonical = parsed.playlistId;
      opensIn = parsed.opensIn;
    } else {
      kind = "podcast";
      // The typed address in normal form, not the redirect target (as sites/resolve).
      canonical = parsed.url.href;
    }
    const content = await readLink(checkedLink(kind, canonical), RESOLVE_FEED_TIMEOUT_MS, now);
    // The row is read fresh here; keeping it saves the feed request that follows a fetch.
    await remember(c.env.CACHE, await listenCacheKey(kind, canonical), content);
    return c.json({ ok: true, kind, canonical, ...(opensIn ? { opensIn } : {}), ...rowFields(kind, canonical, opensIn, content) }, 200);
  } catch (error) {
    // Only the code: an error's own text could hold a piece of the link or of a page.
    const code = listenErrorCode(error);
    console.warn(`listen: resolve failed: ${code}`);
    return c.json({ ok: false, error: code }, 200);
  }
});

/** Runs the jobs at most `limit` at a time, in order. */
async function runLimited(jobs: (() => Promise<void>)[], limit: number): Promise<void> {
  let next = 0;
  const worker = async () => {
    while (next < jobs.length) await (jobs[next++] as () => Promise<void>)();
  };
  await Promise.all(Array.from({ length: Math.min(limit, jobs.length) }, worker));
}

type Outcome = { content: ListenContent } | { error: ListenErrorCode };

listen.openapi(postListenFeed, async (c) => {
  if (!isJsonContentType(c.req.header("content-type"))) return c.json(FEED_INVALID, 400);
  const body = c.req.valid("json") as Partial<z.infer<typeof ListenFeedRequestSchema>> | undefined;
  if (!body || !Array.isArray(body.links)) return c.json(FEED_INVALID, 400);
  const cache = c.env.CACHE;
  const now = Math.floor(Date.now() / 1000);

  // Check every link and find its key. A link sent twice is read once.
  const keys: (string | null)[] = [];
  const refused: (ListenErrorCode | null)[] = [];
  const sources = new Map<string, CheckedLink>();
  for (const link of body.links) {
    try {
      const checked = checkedLink(link.kind, link.canonical);
      const key = await listenCacheKey(link.kind, link.canonical);
      sources.set(key, checked);
      keys.push(key);
      refused.push(null);
    } catch (error) {
      keys.push(null);
      refused.push(listenErrorCode(error));
    }
  }

  const outcomes = new Map<string, Outcome>();
  const missing: string[] = [];
  await Promise.all(
    [...sources.keys()].map(async (key) => {
      try {
        const cached = asCachedContent(await cache.get(key, "json"));
        if (cached) {
          outcomes.set(key, { content: cached });
          return;
        }
      } catch {
        // An unreadable cache entry is a miss.
      }
      missing.push(key);
    }),
  );
  const order = [...sources.keys()];
  missing.sort((a, b) => order.indexOf(a) - order.indexOf(b));

  const started = performance.now();
  await runLimited(
    missing.map((key) => async () => {
      try {
        const remaining = REQUEST_BUDGET_MS - (performance.now() - started);
        if (remaining < MIN_LINK_MS) throw new ListenFailure("timeout");
        const content = await readLink(sources.get(key)!, Math.min(LINK_TIMEOUT_MS, remaining), now);
        outcomes.set(key, { content });
        await remember(cache, key, content);
      } catch (error) {
        // Failures are not cached.
        outcomes.set(key, { error: listenErrorCode(error) });
      }
    }),
    CONCURRENCY,
  );

  const rows = body.links.map((link, index) => {
    const key = keys[index];
    const outcome = key ? outcomes.get(key) : undefined;
    if (!outcome || "error" in outcome) {
      const error = refused[index] ?? (outcome && "error" in outcome ? outcome.error : "fetch_failed");
      // Only the index and the code.
      console.warn(`listen: link ${index} failed: ${error}`);
      return { index, ok: false, error };
    }
    return { index, ok: true, ...rowFields(link.kind, link.canonical, (link.opensIn ?? null) as OpensIn | null, outcome.content) };
  });
  return c.json({ rows }, 200);
});
