// The Cron Trigger morning refresh (task 225; plan plans/2026-11-15-v1-build.md,
// plans/2026-11-24-account-and-subscription.md phase B6).
//
// What it does: fetches the followed sites that subscribed accounts have
// synced (table sync_sites) and writes them to the same KV entries that
// POST /v1/feed reads, so an app opened soon after a run is answered from the
// cache. The same run also removes expired AI-use marks
// (`clearExpiredUseMarks`, below: housekeeping on anonymous rows, no AI).
//
// THE RULES IT KEEPS
//
// - Followed sites only. It never runs AI, for anyone, whatever the tier (the
//   user's decision of 2026-11-27, plans/2026-11-27-two-tiers-and-own-ai-key.md).
//   It does not import the discover route, the AI gate or the daily searches,
//   and it never calls Anthropic.
// - Only accounts whose stored entitlement is active at the moment of the run
//   (either tier) count. The stored row decides, with the same test as
//   `isActive` in entitlements.ts, written once more in SQL below (a test pins
//   the two together): one of the two products, state exactly "active", no
//   revocation, an expiry in whole Unix milliseconds later than now. It never
//   asks Apple: a row that says active but whose expiry has passed is simply
//   not active, so a lapsed account's sites are skipped and cost no fetch. On
//   a lapse everything server-side pauses.
// - Sites are fetched through `readSite` (so through `safeFetch`: https only,
//   no private or local hosts, size and time caps) and stored under
//   `siteCacheKey` with `SITE_TTL`, exactly as the feed route stores them. A
//   site followed by many accounts is one row of the query and one fetch.
// - Nothing per user leaves the database: the query returns no user IDs, KV
//   keys are the feed route's hashes plus one fixed cursor key holding a
//   number, and the log line holds counts only (no URL, no user ID, no error
//   text).
// - The run never throws. A failing site, an unreadable database, a KV error
//   or a bad clock each end in a fixed log line.
//
// BOUNDS (Cloudflare's limits pages, read 2026-11-27; memory/architecture.md
// has the quotes). Designed to the Workers Free plan:
// - 50 subrequests to outside hosts per invocation, every redirect hop
//   counted. `safeFetch` follows at most 3 redirects, so a site can cost 4:
//   at most 12 sites per run (48).
// - D1: 50 queries per invocation on Free. A run makes one or two.
// - KV: 1,000 writes a day on Free, shared with the feed route. A site costs at
//   most 2 writes (its items and, for a page or a feed with undated items, its
//   first-seen record); the cursor 1 when it moves.
// - 6 simultaneous outgoing connections per invocation: 6 sites at a time.
// - CPU: 10 ms per Cron Trigger invocation on Free, which one ordinary feed's
//   parse already exceeds (the same reason POST /v1/feed needs the Paid plan),
//   so on Free a run will be ended by the platform after about one site.
//   Nothing here can measure CPU time; the cap below is what keeps a run small.
// - Wall time: 15 minutes per Cron Trigger invocation. A run takes at most
//   RUN_BUDGET_MS of fetching.
//
// The rest: sites are taken in a fixed order (url, mode, feed URL), 12 at a
// time, and the next run starts where this one stopped (the cursor in KV),
// wrapping to the start when a page comes back short. There is no column for
// when a site was last refreshed (adding one needs a migration), so this
// round-robin stands in for "oldest-refreshed first". The cursor is written
// before any fetch, so a run the platform ends early still moves it on and one
// heavy site cannot stall the rotation.
import { AI_SUBSCRIPTION_PRODUCT_ID, SUBSCRIPTION_PRODUCT_ID } from "./entitlements.ts";
import { SITE_TTL, checkedUrl, readSite, siteCacheKey, type SiteSource } from "./site-reader.ts";

/** Sites fetched in one run at most (see BOUNDS). */
export const MAX_SITES_PER_RUN = 12;
/** Sites fetched at the same time (Workers allow 6 open connections per invocation). */
export const REFRESH_CONCURRENCY = 6;
/** Time for one site, as in the feed route: every redirect hop plus the body. */
export const REFRESH_SITE_TIMEOUT_MS = 6000;
/** Time for all the fetching of one run. A site not started by then waits for a later run. */
export const RUN_BUDGET_MS = 60_000;
/** A site is not started with less than this left. */
const MIN_SITE_MS = 500;

/** The one KV key the run owns: the offset of the next run's first site, a plain number. Holds no URL and no user. */
export const REFRESH_CURSOR_KEY = "feed:cron:v1:offset";
/** A cursor above this is not believed (the sites table holds at most 50 live sites per account). */
const MAX_CURSOR = 10_000_000;

/** The same clock rule as entitlements.ts: whole Unix milliseconds, not before 2020-09-13, before the year 2286. */
const isUsableClock = (now: number) => Number.isInteger(now) && now >= 1.6e12 && now < 1e13;

/**
 * Removes the expired rows of `ai_search_marks` (src/lib/ai-use-marks.ts):
 * marks are ignored once `expires_at` is not later than now, but until this
 * run only the next account deletion removed them. One DELETE of anonymous
 * rows (a mark's ID is a keyed hash, its only other column the expiry); the
 * same statement the deletion's batch runs. Nothing about AI search is read
 * or decided here, and nothing is called. Skipped with an unusable clock (a
 * wrong "now" could remove live marks). Never throws; returns the number of
 * rows removed, or null when nothing was done.
 */
export async function clearExpiredUseMarks(db: D1Database, nowMs: number): Promise<number | null> {
  if (!isUsableClock(nowMs)) {
    console.error("morning-refresh: clock unusable");
    return null;
  }
  try {
    const result = await db.prepare("DELETE FROM ai_search_marks WHERE expires_at <= ?1").bind(nowMs).run();
    const removed = typeof result.meta?.changes === "number" ? result.meta.changes : 0;
    console.log(`morning-refresh: ${removed} expired use marks cleared`);
    return removed;
  } catch {
    // Never the error's text.
    console.error("morning-refresh: use marks not cleared");
    return null;
  }
}

/** One followed site as synced, before it is checked. */
export type SyncedSite = { url: string; mode: string; feedUrl: string | null };

/**
 * One page of the distinct followed sites of every account that has an
 * entitlement active at `now` (Unix ms), in a fixed order. Returns no user
 * IDs. Throws on a D1 error (the caller logs a fixed line).
 *
 * The EXISTS clause is `isActive` (src/lib/entitlements.ts) in SQL: a known
 * product, state exactly 'active', revoked_at null, expires_at a whole Unix
 * millisecond time in [1e12, 1e13) later than now. test/morning-refresh.test.ts
 * checks the two agree row by row. Tombstones (deleted_at set) are left out.
 */
export async function subscribedSitesPage(db: D1Database, now: number, limit: number, offset: number): Promise<SyncedSite[]> {
  const { results } = await db
    .prepare(
      `SELECT DISTINCT s.url AS url, s.mode AS mode, s.feed_url AS feedUrl
       FROM sync_sites AS s
       WHERE s.deleted_at IS NULL
         AND s.url IS NOT NULL
         AND s.mode IS NOT NULL
         AND EXISTS (
           SELECT 1 FROM entitlements AS e
           WHERE e.user_id = s.user_id
             AND e.product_id IN (?, ?)
             AND e.state = 'active'
             AND e.revoked_at IS NULL
             AND typeof(e.expires_at) IN ('integer', 'real')
             AND e.expires_at = CAST(e.expires_at AS INTEGER)
             AND e.expires_at >= 1000000000000
             AND e.expires_at < 10000000000000
             AND e.expires_at > ?
         )
       ORDER BY s.url, s.mode, s.feed_url
       LIMIT ? OFFSET ?`,
    )
    .bind(SUBSCRIPTION_PRODUCT_ID, AI_SUBSCRIPTION_PRODUCT_ID, now, limit, offset)
    .all<{ url: unknown; mode: unknown; feedUrl: unknown }>();
  return results
    .filter((row) => typeof row.url === "string" && typeof row.mode === "string")
    .map((row) => ({ url: row.url as string, mode: row.mode as string, feedUrl: typeof row.feedUrl === "string" ? row.feedUrl : null }));
}

/** The checked source of a synced site, built as POST /v1/feed builds it; null when the feed route would refuse it. */
function sourceOf(site: SyncedSite): SiteSource | null {
  try {
    const url = checkedUrl(site.url);
    if (site.mode === "feed") {
      if (site.feedUrl === null) return null;
      return { url, mode: "feed", feedUrl: checkedUrl(site.feedUrl) };
    }
    if (site.mode === "links") return { url, mode: "links" };
    return null;
  } catch {
    return null;
  }
}

/** What a run did, in counts only. */
export type RefreshSummary = {
  /** Distinct sites in this run's page. */
  sites: number;
  /** Fetched and written to the cache. */
  refreshed: number;
  /** Fetched, but the result rests on a guess and was not cached (as the feed route does), or the cache write failed. */
  notCached: number;
  /** Could not be read (any site error). */
  failed: number;
  /** Not an address the feed route would accept. */
  invalid: number;
  /** Not started because the run's time ran out. */
  deferred: number;
};

const EMPTY: RefreshSummary = { sites: 0, refreshed: 0, notCached: 0, failed: 0, invalid: 0, deferred: 0 };

async function readCursor(cache: KVNamespace): Promise<number> {
  try {
    const text = await cache.get(REFRESH_CURSOR_KEY);
    const value = text === null ? 0 : Number(text);
    return Number.isInteger(value) && value >= 0 && value <= MAX_CURSOR ? value : 0;
  } catch {
    console.warn("morning-refresh: cursor read failed");
    return 0;
  }
}

/** Runs the jobs at most `limit` at a time, in order. */
async function runLimited(jobs: (() => Promise<void>)[], limit: number): Promise<void> {
  let next = 0;
  const worker = async () => {
    while (next < jobs.length) await (jobs[next++] as () => Promise<void>)();
  };
  await Promise.all(Array.from({ length: Math.min(limit, jobs.length) }, worker));
}

/**
 * One morning refresh at `nowMs` (Unix ms; the handler passes the real clock).
 * Never throws; returns what it did and logs it as one line of counts.
 */
export async function morningRefresh(env: { DB: D1Database; CACHE: KVNamespace }, nowMs: number): Promise<RefreshSummary> {
  try {
    if (!isUsableClock(nowMs)) {
      console.error("morning-refresh: clock unusable");
      return { ...EMPTY };
    }
    const cache = env.CACHE;
    const cursor = await readCursor(cache);

    let offset = cursor;
    let page: SyncedSite[];
    try {
      page = await subscribedSitesPage(env.DB, nowMs, MAX_SITES_PER_RUN, offset);
      if (page.length === 0 && offset > 0) {
        // The list has shrunk below the cursor: start again from the top.
        offset = 0;
        page = await subscribedSitesPage(env.DB, nowMs, MAX_SITES_PER_RUN, offset);
      }
    } catch {
      // Never the error's text: D1's messages can carry bound values.
      console.error("morning-refresh: site list unreadable");
      return { ...EMPTY };
    }

    // Move the cursor before fetching, so a run ended early still moves on.
    const next = page.length < MAX_SITES_PER_RUN ? 0 : offset + MAX_SITES_PER_RUN;
    if (next !== cursor) {
      try {
        await cache.put(REFRESH_CURSOR_KEY, String(next));
      } catch {
        console.warn("morning-refresh: cursor write failed");
      }
    }

    const summary: RefreshSummary = { ...EMPTY };
    // Check every site and find its key. A site that appears twice (the same
    // address in another spelling the checker makes equal) is read once.
    const sources = new Map<string, SiteSource>();
    for (const site of page) {
      const source = sourceOf(site);
      if (!source) {
        summary.invalid += 1;
        continue;
      }
      sources.set(await siteCacheKey(source), source);
    }
    summary.sites = sources.size;

    const now = Math.floor(nowMs / 1000);
    const started = performance.now();
    await runLimited(
      [...sources].map(([key, source]) => async () => {
        const remaining = RUN_BUDGET_MS - (performance.now() - started);
        if (remaining < MIN_SITE_MS) {
          summary.deferred += 1;
          return;
        }
        let result: Awaited<ReturnType<typeof readSite>>;
        try {
          result = await readSite(source, cache, now, { timeoutMs: Math.min(REFRESH_SITE_TIMEOUT_MS, remaining) });
        } catch {
          summary.failed += 1;
          return;
        }
        if (!result.cacheable) {
          summary.notCached += 1;
          return;
        }
        try {
          await cache.put(key, JSON.stringify(result.site), { expirationTtl: SITE_TTL });
          summary.refreshed += 1;
        } catch {
          summary.notCached += 1;
        }
      }),
      REFRESH_CONCURRENCY,
    );

    console.log(
      `morning-refresh: ${summary.sites} sites, ${summary.refreshed} refreshed, ${summary.notCached} not cached, ${summary.failed} failed, ${summary.invalid} invalid, ${summary.deferred} deferred`,
    );
    return summary;
  } catch {
    console.error("morning-refresh: unexpected error");
    return { ...EMPTY };
  }
}
