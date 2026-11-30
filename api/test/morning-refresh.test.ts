// The Cron Trigger morning refresh (task 225, src/lib/morning-refresh.ts).
//
// Users, entitlement rows and synced sites are written straight into D1;
// every outbound request goes to a stubbed fetch that records it and answers
// only the sites' own addresses, so nothing leaves the test. App Store and
// Anthropic secrets are set (test-only values) in the tests that check that
// neither is ever called, so "no call" is not just "not configured".
import { applyD1Migrations, createExecutionContext, createScheduledController, waitOnExecutionContext } from "cloudflare:test";
import { env, exports } from "cloudflare:workers";
import { afterEach, beforeAll, beforeEach, describe, expect, it, vi } from "vitest";
import worker from "../src/index.ts";
import { AI_SUBSCRIPTION_PRODUCT_ID, SUBSCRIPTION_PRODUCT_ID, isActive } from "../src/lib/entitlements.ts";
import {
  MAX_SCAN_CHUNKS,
  MAX_SITES_PER_RUN,
  REFRESH_CONCURRENCY,
  REFRESH_CURSOR_KEY,
  RUN_BUDGET_MS,
  SCAN_CHUNK_ROWS,
  clearExpiredUseMarks,
  morningRefresh,
  subscribedSitesPage,
} from "../src/lib/morning-refresh.ts";
import { siteCacheKey, type SiteSource } from "../src/lib/site-reader.ts";
import moduleText from "../src/lib/morning-refresh.ts?raw";
import { ANTHROPIC_HOST } from "../src/llm/anthropic.ts";
import wranglerConfig from "../wrangler.jsonc?raw";
// Written by hand in the shape of real feeds and pages; no real site was fetched.
import links from "./fixtures/sites/links.html?raw";
import rss2 from "./fixtures/sites/rss2.xml?raw";
import { startWorker } from "./start-worker.ts";

startWorker();

/** Monday 16 November 2026, 15:00 UTC. The fixtures' dates are written around it. */
const NOW = new Date("2026-11-16T15:00:00Z");
const NOW_MS = NOW.getTime();
const DAY = 86_400_000;
const MONTH_AHEAD = NOW_MS + 30 * DAY;

const NEWS = { url: "https://news.example.com/science/", mode: "feed", feedUrl: "https://news.example.com/science/feed/" } as const;
const WORLD = { url: "https://daily.example.org/world/", mode: "links", feedUrl: null } as const;
const BLOG = { url: "https://blog.example.org/notes/", mode: "feed", feedUrl: "https://blog.example.org/notes/rss" } as const;

type Site = { url: string; mode: string; feedUrl: string | null };
type Reply = () => Response | Promise<Response>;
const html = (text: string): Reply => () => new Response(text, { headers: { "content-type": "text/html; charset=utf-8" } });
const xml = (text: string): Reply => () => new Response(text, { headers: { "content-type": "application/xml" } });

/** A small dated RSS feed for site `n`. */
const smallFeed = (n: number) =>
  `<?xml version="1.0"?><rss version="2.0"><channel><title>Site ${n}</title>` +
  `<item><title>Headline number ${n} from the site</title><link>https://cap${n}.example.com/story/${n}</link>` +
  `<pubDate>Mon, 16 Nov 2026 14:00:00 +0000</pubDate></item></channel></rss>`;

/** Replaces outbound fetch: records every request, answers the table, fails anything else (nothing reaches the network). */
function mockWeb(replies: Record<string, Reply>) {
  const calls: string[] = [];
  vi.spyOn(globalThis, "fetch").mockImplementation(async (input, init) => {
    const request = new Request(input, init);
    calls.push(request.url);
    const reply = replies[request.url];
    if (!reply) throw new Error("Unexpected outbound request");
    return reply();
  });
  return calls;
}

const web = { [NEWS.feedUrl]: xml(rss2), [WORLD.url]: html(links), [BLOG.feedUrl]: xml(rss2) };

// ─────────────────────────── the world in D1 ───────────────────────────

let userCount = 0;
async function addUser(): Promise<string> {
  userCount += 1;
  const id = `user-225-${userCount}-${crypto.randomUUID()}`;
  await env.DB.prepare(`INSERT INTO "user" (id, name, email) VALUES (?, ?, ?)`).bind(id, "", `${id}@example.com`).run();
  return id;
}

type Row = { productId: string; state: string; expiresAt: number | null; revokedAt: number | null; confirmedAt?: number | null };
const ACTIVE_BASE: Row = { productId: SUBSCRIPTION_PRODUCT_ID, state: "active", expiresAt: MONTH_AHEAD, revokedAt: null };
const ACTIVE_AI: Row = { productId: AI_SUBSCRIPTION_PRODUCT_ID, state: "active", expiresAt: MONTH_AHEAD, revokedAt: null };
/** Says active, but the expiry has passed (a renewal Apple has not reported yet). */
const LOOKS_LAPSED: Row = { productId: AI_SUBSCRIPTION_PRODUCT_ID, state: "active", expiresAt: NOW_MS - 60_000, revokedAt: null };

let transactionCount = 0;
async function addEntitlement(userId: string, row: Row): Promise<void> {
  transactionCount += 1;
  await env.DB.prepare(
    `INSERT INTO entitlements (original_transaction_id, user_id, product_id, environment, state, expires_at, revoked_at, signed_at, updated_at, confirmed_at)
     VALUES (?, ?, ?, 'Production', ?, ?, ?, ?, ?, ?)`,
  )
    .bind(`2000000${String(transactionCount).padStart(8, "0")}`, userId, row.productId, row.state, row.expiresAt, row.revokedAt, NOW_MS - DAY, NOW_MS - DAY, row.confirmedAt ?? null)
    .run();
}

let siteRowCount = 0;
async function follow(userId: string, site: Site, deleted = false): Promise<void> {
  siteRowCount += 1;
  await env.DB.prepare(
    `INSERT INTO sync_sites (user_id, id, updated_at, deleted_at, revision, changed_at, url, title, category, mode, feed_url, created_at)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
  )
    .bind(
      userId,
      crypto.randomUUID(),
      NOW_MS - DAY,
      deleted ? NOW_MS - DAY : null,
      siteRowCount,
      NOW_MS - DAY,
      deleted ? null : site.url,
      deleted ? null : "Title",
      deleted ? null : "News",
      deleted ? null : site.mode,
      deleted ? null : site.feedUrl,
      deleted ? null : NOW_MS - 2 * DAY,
    )
    .run();
}

/** Many live site rows for one user in one batch (straight into D1, so past the sync routes' cap of 50). */
async function followMany(userId: string, sites: Site[]): Promise<void> {
  const statements = sites.map((site) => {
    siteRowCount += 1;
    return env.DB.prepare(
      `INSERT INTO sync_sites (user_id, id, updated_at, deleted_at, revision, changed_at, url, title, category, mode, feed_url, created_at)
       VALUES (?, ?, ?, NULL, ?, ?, ?, 'Title', 'News', ?, ?, ?)`,
    ).bind(userId, crypto.randomUUID(), NOW_MS - DAY, siteRowCount, NOW_MS - DAY, site.url, site.mode, site.feedUrl, NOW_MS - 2 * DAY);
  });
  for (let start = 0; start < statements.length; start += 100) await env.DB.batch(statements.slice(start, start + 100));
}

/** A user with these entitlement rows who follows these sites. */
async function account(rows: Row[], sites: Site[]): Promise<string> {
  const id = await addUser();
  for (const row of rows) await addEntitlement(id, row);
  for (const site of sites) await follow(id, site);
  return id;
}

async function kvKeys(): Promise<string[]> {
  const names: string[] = [];
  let cursor: string | undefined;
  for (;;) {
    const page = await env.CACHE.list(cursor ? { cursor } : {});
    names.push(...page.keys.map((key) => key.name));
    if (page.list_complete) return names;
    cursor = page.cursor;
  }
}

async function clearCache(): Promise<void> {
  for (const name of await kvKeys()) await env.CACHE.delete(name);
}

const source = (site: Site): SiteSource =>
  site.mode === "feed" ? { url: new URL(site.url), mode: "feed", feedUrl: new URL(site.feedUrl as string) } : { url: new URL(site.url), mode: "links" };

/** Every console line, joined, while `spy` is on. */
function captureLogs() {
  const lines: string[] = [];
  for (const method of ["log", "info", "warn", "error", "debug"] as const) {
    vi.spyOn(console, method).mockImplementation((...args: unknown[]) => {
      lines.push(args.map(String).join(" "));
    });
  }
  return lines;
}

beforeAll(async () => {
  await applyD1Migrations(env.DB, env.TEST_MIGRATIONS);
});

beforeEach(async () => {
  vi.useFakeTimers({ toFake: ["Date"], now: NOW });
  await env.DB.batch([
    env.DB.prepare("DELETE FROM sync_sites"),
    env.DB.prepare("DELETE FROM entitlements"),
    env.DB.prepare("DELETE FROM ai_searches"),
    env.DB.prepare(`DELETE FROM "user"`),
  ]);
  await clearCache();
});

afterEach(() => {
  vi.useRealTimers();
  vi.restoreAllMocks();
});

// ───────────────────────────── the tests ─────────────────────────────

describe("who is refreshed", () => {
  it("skips every account without an active entitlement: no fetch, nothing written to KV", async () => {
    const calls = mockWeb(web);
    const others: Site[] = [1, 2, 3, 4, 5, 6, 7, 8, 9].map((n) => ({ url: `https://cap${n}.example.com/`, mode: "feed", feedUrl: `https://cap${n}.example.com/feed` }));
    await account([], [others[0] as Site]); // no row at all
    await account([{ ...ACTIVE_BASE, state: "expired", expiresAt: NOW_MS - DAY }], [others[1] as Site]);
    await account([LOOKS_LAPSED], [others[2] as Site]);
    await account([{ ...ACTIVE_BASE, state: "grace_period" }], [others[3] as Site]);
    await account([{ ...ACTIVE_BASE, state: "billing_retry" }], [others[4] as Site]);
    await account([{ ...ACTIVE_BASE, state: "revoked", revokedAt: NOW_MS - DAY }], [others[5] as Site]);
    await account([{ ...ACTIVE_BASE, revokedAt: NOW_MS - DAY }], [others[6] as Site]); // active, but refunded
    await account([{ ...ACTIVE_BASE, productId: "technology.artisan.seasign.yearly" }], [others[7] as Site]);
    await account([{ ...ACTIVE_BASE, expiresAt: NOW_MS }], [others[8] as Site]); // expiry equal to now

    const summary = await morningRefresh(env, NOW_MS);

    expect(calls).toEqual([]);
    expect(summary).toEqual({ sites: 0, refreshed: 0, notCached: 0, failed: 0, invalid: 0, deferred: 0 });
    expect(await kvKeys()).toEqual([]);
  });

  it("refreshes each subscribed site once, however many accounts follow it, and only those", async () => {
    const calls = mockWeb(web);
    await account([ACTIVE_BASE], [NEWS, WORLD]);
    await account([ACTIVE_AI], [NEWS]);
    // Follows NEWS too (fetched anyway, for the others) and BLOG (followed by nobody else: never fetched).
    await account([LOOKS_LAPSED], [NEWS, BLOG]);
    await account([], [BLOG]);

    const summary = await morningRefresh(env, NOW_MS);

    expect(calls.sort()).toEqual([WORLD.url, NEWS.feedUrl].sort());
    expect(summary).toMatchObject({ sites: 2, refreshed: 2, failed: 0, invalid: 0, deferred: 0 });
    const keys = await kvKeys();
    expect(keys).toContain(await siteCacheKey(source(NEWS)));
    expect(keys).toContain(await siteCacheKey(source(WORLD)));
    expect(keys).not.toContain(await siteCacheKey(source(BLOG)));
  });

  it("an account with a lapsed row and an active one is refreshed (one active row is enough)", async () => {
    const calls = mockWeb(web);
    await account([LOOKS_LAPSED, { ...ACTIVE_BASE, state: "expired" }, ACTIVE_BASE], [NEWS]);
    await morningRefresh(env, NOW_MS);
    expect(calls).toEqual([NEWS.feedUrl]);
  });

  it("leaves out deleted sites (tombstones)", async () => {
    const calls = mockWeb(web);
    const id = await account([ACTIVE_BASE], [WORLD]);
    await follow(id, NEWS, true);
    const summary = await morningRefresh(env, NOW_MS);
    expect(calls).toEqual([WORLD.url]);
    expect(summary.sites).toBe(1);
  });

  it("the SQL test agrees with isActive row by row", async () => {
    const rows: Row[] = [
      ACTIVE_BASE,
      ACTIVE_AI,
      LOOKS_LAPSED,
      { ...ACTIVE_BASE, expiresAt: NOW_MS },
      { ...ACTIVE_BASE, expiresAt: NOW_MS + 1 },
      { ...ACTIVE_BASE, state: "expired" },
      { ...ACTIVE_BASE, state: "grace_period" },
      { ...ACTIVE_BASE, state: "billing_retry" },
      { ...ACTIVE_BASE, state: "revoked" },
      { ...ACTIVE_BASE, state: "upgraded" },
      { ...ACTIVE_BASE, state: "Active" },
      { ...ACTIVE_BASE, state: "" },
      { ...ACTIVE_BASE, revokedAt: NOW_MS - DAY },
      { ...ACTIVE_BASE, revokedAt: 0 },
      { ...ACTIVE_BASE, productId: "technology.artisan.seasign.yearly" },
      { ...ACTIVE_BASE, productId: "" },
      { ...ACTIVE_BASE, expiresAt: null },
      { ...ACTIVE_BASE, expiresAt: Math.floor(MONTH_AHEAD / 1000) }, // seconds, not ms
      { ...ACTIVE_BASE, expiresAt: MONTH_AHEAD * 1000 }, // microseconds
      { ...ACTIVE_BASE, expiresAt: MONTH_AHEAD + 0.5 }, // not a whole millisecond
      { ...ACTIVE_BASE, expiresAt: 9_999_999_999_999 },
      { ...ACTIVE_BASE, expiresAt: 10_000_000_000_000 },
    ];
    const expected: string[] = [];
    for (const [index, row] of rows.entries()) {
      const site = { url: `https://parity${index}.example.com/`, mode: "links", feedUrl: null };
      await account([row], [site]);
      if (isActive({ productId: row.productId, state: row.state, expiresAt: row.expiresAt, revokedAt: row.revokedAt }, NOW_MS)) expected.push(site.url);
    }
    const page = await subscribedSitesPage(env.DB, NOW_MS, 100, 0);
    expect(page.map((site) => site.url).sort()).toEqual(expected.sort());
    // The matrix is not trivially one-sided.
    expect(expected.length).toBe(4);
  });

  it("does nothing with a clock it cannot trust", async () => {
    const calls = mockWeb(web);
    await account([ACTIVE_BASE], [NEWS]);
    const logs = captureLogs();
    for (const clock of [Number.NaN, 0, -1, Math.floor(NOW_MS / 1000), NOW_MS + 0.5]) {
      expect((await morningRefresh(env, clock)).sites).toBe(0);
    }
    expect(calls).toEqual([]);
    expect(await kvKeys()).toEqual([]);
    expect(new Set(logs)).toEqual(new Set(["morning-refresh: clock unusable"]));
  });
});

describe("never AI, never Apple", () => {
  it("the scheduled handler calls neither Anthropic nor Apple and touches no AI search, with every secret set", async () => {
    const calls = mockWeb(web);
    // An AI subscriber never confirmed by Apple (the AI gate would re-ask
    // Apple first), one whose renewal looks lapsed (sync's re-check would ask
    // Apple), and a base subscriber.
    await account([{ ...ACTIVE_AI, confirmedAt: null }], [NEWS]);
    await account([LOOKS_LAPSED], [BLOG]);
    await account([ACTIVE_BASE], [WORLD]);
    const withSecrets = {
      ...env,
      ANTHROPIC_API_KEY: "test-only-anthropic-key-225-not-real-0123456789",
      APPSTORE_KEY: "-----BEGIN PRIVATE KEY-----\ntest-only\n-----END PRIVATE KEY-----\n",
      APPSTORE_KEY_ID: "TESTKEY225",
      APPSTORE_ISSUER_ID: "57246542-96fe-1a63-e053-0824d0110225",
    } as unknown as CloudflareBindings;

    const ctx = createExecutionContext();
    await worker.scheduled(createScheduledController({ scheduledTime: NOW, cron: "*/30 10-16 * * *" }), withSecrets, ctx);
    await waitOnExecutionContext(ctx);

    expect(calls.sort()).toEqual([NEWS.feedUrl, WORLD.url].sort());
    for (const url of calls) {
      const host = new URL(url).host;
      expect(host).not.toBe(ANTHROPIC_HOST);
      expect(host).not.toMatch(/apple\.com$/);
    }
    const searches = await env.DB.prepare("SELECT COUNT(*) AS n FROM ai_searches").first<{ n: number }>();
    expect(searches?.n).toBe(0);
    // Entitlement rows are read, never written (no re-check stamped them).
    const confirmed = await env.DB.prepare("SELECT COUNT(*) AS n FROM entitlements WHERE confirmed_at IS NOT NULL").first<{ n: number }>();
    expect(confirmed?.n).toBe(0);
  });

  it("the module imports nothing of AI search or Apple", () => {
    const imports = [...moduleText.matchAll(/^import .* from "(.+)";$/gm)].map((match) => match[1]);
    expect(imports.sort()).toEqual(["./entitlements.ts", "./site-reader.ts"]);
    const code = moduleText.replace(/^\s*\/\/.*$/gm, "");
    expect(code).not.toMatch(/ai-gate|ai-searches|discover|anthropic|appstore|apple-recheck|renewal-recheck|refreshFromApple/i);
  });

  it("wrangler.jsonc schedules one cron expression", () => {
    const config = JSON.parse(wranglerConfig.replace(/\/\*[\s\S]*?\*\//g, "").replace(/^\s*\/\/.*$/gm, "")) as { triggers?: { crons?: string[] } };
    expect(config.triggers?.crons).toEqual(["*/30 10-16 * * *"]);
  });
});

describe("the feed cache", () => {
  it("after a run, POST /v1/feed answers those sites from the cache with no fetch", async () => {
    const calls = mockWeb(web);
    await account([ACTIVE_BASE], [NEWS, WORLD]);
    await morningRefresh(env, NOW_MS);
    const fetchedByCron = calls.length;
    expect(fetchedByCron).toBe(2);

    const response = await exports.default.fetch("https://example.com/v1/feed", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ sites: [NEWS, { url: WORLD.url, mode: "links" }] }),
    });
    expect(response.status).toBe(200);
    const body = (await response.json()) as { items: unknown[]; sites: { ok: boolean }[] };
    expect(body.sites).toEqual([
      { index: 0, ok: true },
      { index: 1, ok: true },
    ]);
    expect(body.items.length).toBeGreaterThan(0);
    expect(calls.length).toBe(fetchedByCron);
  });

  it("writes only the feed route's hashed keys and its own cursor: nothing per user, no URL", async () => {
    mockWeb(web);
    const ids = [await account([ACTIVE_BASE], [NEWS, WORLD]), await account([ACTIVE_AI], [NEWS])];
    await morningRefresh(env, NOW_MS);
    const keys = await kvKeys();
    expect(keys.length).toBeGreaterThan(0);
    for (const key of keys) {
      expect(key).toMatch(/^(feed:site:v1:[0-9a-f]{64}|feed:seen:v1:[0-9a-f]{64}|feed:cron:v1:offset)$/);
      for (const id of ids) expect(key).not.toContain(id);
    }
  });

  it("logs counts only: no address, host or user ID", async () => {
    mockWeb({ ...web, [BLOG.feedUrl]: () => new Response("nope", { status: 500 }) });
    const secretSite: Site = { url: "https://private-tok-5550123.example.com/", mode: "feed", feedUrl: "https://private-tok-5550123.example.com/feed" };
    const ids = [await account([ACTIVE_BASE], [NEWS, WORLD, BLOG, secretSite])];
    const logs = captureLogs();
    await morningRefresh(env, NOW_MS);
    expect(logs).toContain("morning-refresh: 4 sites, 2 refreshed, 0 not cached, 2 failed, 0 invalid, 0 deferred");
    const all = logs.join("\n");
    for (const site of [NEWS, WORLD, BLOG, secretSite]) {
      expect(all).not.toContain(new URL(site.url).host);
    }
    expect(all).not.toContain("tok-5550123");
    for (const id of ids) expect(all).not.toContain(id);
  });
});

describe("bounds", () => {
  it(`takes at most ${MAX_SITES_PER_RUN} sites a run, in order, and the next run carries on where it stopped`, async () => {
    const count = 30;
    const sites: Site[] = Array.from({ length: count }, (_, i) => {
      const n = String(i).padStart(2, "0");
      return { url: `https://cap${n}.example.com/`, mode: "feed", feedUrl: `https://cap${n}.example.com/feed` };
    });
    const replies: Record<string, Reply> = {};
    for (const [i, site] of sites.entries()) replies[site.feedUrl as string] = xml(smallFeed(i));
    const calls = mockWeb(replies);
    await account([ACTIVE_BASE], sites.slice(0, 20));
    await account([ACTIVE_AI], sites.slice(10));

    const runs: string[][] = [];
    for (let run = 0; run < 4; run += 1) {
      const before = calls.length;
      await morningRefresh(env, NOW_MS + run * 30 * 60_000);
      runs.push(calls.slice(before).sort());
    }
    const feedUrls = sites.map((site) => site.feedUrl as string);
    expect(runs[0]).toEqual(feedUrls.slice(0, 12));
    expect(runs[1]).toEqual(feedUrls.slice(12, 24));
    expect(runs[2]).toEqual(feedUrls.slice(24, 30));
    expect(runs[3]).toEqual(feedUrls.slice(0, 12)); // wrapped round
    // No run makes more outside requests than the Free plan's 50.
    for (const run of runs) expect(run.length).toBeLessThanOrEqual(MAX_SITES_PER_RUN);
    expect(await env.CACHE.get(REFRESH_CURSOR_KEY)).toBe("12");
  });

  it("starts from the top when the list has shrunk below the cursor, and ignores a cursor it cannot read", async () => {
    const calls = mockWeb(web);
    await account([ACTIVE_BASE], [NEWS, WORLD]);
    await env.CACHE.put(REFRESH_CURSOR_KEY, "100");
    await morningRefresh(env, NOW_MS);
    expect(calls.sort()).toEqual([NEWS.feedUrl, WORLD.url].sort());
    expect(await env.CACHE.get(REFRESH_CURSOR_KEY)).toBe("0");

    calls.length = 0;
    await env.CACHE.put(REFRESH_CURSOR_KEY, "-3");
    await morningRefresh(env, NOW_MS);
    expect(calls.sort()).toEqual([NEWS.feedUrl, WORLD.url].sort());
  });

  it("skips synced addresses the feed route would refuse, without fetching them", async () => {
    const calls = mockWeb(web);
    await account(
      [ACTIVE_BASE],
      [
        NEWS,
        { url: "http://plain.example.com/", mode: "links", feedUrl: null },
        { url: "https://10.0.0.1/", mode: "links", feedUrl: null },
        { url: "https://localhost/", mode: "links", feedUrl: null },
        { url: "https://nofeed.example.com/", mode: "feed", feedUrl: null },
        { url: "https://odd.example.com/", mode: "podcast", feedUrl: null },
      ],
    );
    const summary = await morningRefresh(env, NOW_MS);
    expect(calls).toEqual([NEWS.feedUrl]);
    expect(summary).toMatchObject({ sites: 1, refreshed: 1, invalid: 5 });
  });

  it("refused rows and other spellings of one site spend no slot: another account's site is refreshed on every run (task 235)", async () => {
    // One account's 50 rows: 25 http addresses, which sort before every https
    // one, and 25 spellings of one page that the checker makes one address.
    const junk: Site[] = [];
    for (let n = 0; n < 25; n += 1) junk.push({ url: `http://aa-junk-${String(n).padStart(2, "0")}.example.com/`, mode: "links", feedUrl: null });
    const SAME = "https://dup.example.com/";
    for (let n = 0; n < 25; n += 1) junk.push({ url: `${SAME}#${String(n).padStart(2, "0")}`, mode: "links", feedUrl: null });
    const good: Site = { url: "https://zz-good.example.com/", mode: "feed", feedUrl: "https://zz-good.example.com/feed" };
    const calls = mockWeb({ [SAME]: html(links), [good.feedUrl as string]: xml(smallFeed(1)) });
    await account([ACTIVE_BASE], junk);
    await account([ACTIVE_AI], [good]);

    for (let run = 0; run < 3; run += 1) {
      const before = calls.length;
      const summary = await morningRefresh(env, NOW_MS + run * 30 * 60_000);
      // The one page is read once, whatever its spellings; the other account's site every run.
      expect(calls.slice(before).sort()).toEqual([SAME, good.feedUrl].sort());
      expect(summary).toMatchObject({ sites: 2, refreshed: 2, invalid: 25, deferred: 0 });
    }
    expect(await env.CACHE.get(REFRESH_CURSOR_KEY)).toBeNull(); // the list ends within each run: the cursor stays at the start
  });

  it(`fills the ${MAX_SITES_PER_RUN} slots with distinct fetchable sites and the cursor stops at the row that filled the last one`, async () => {
    const sites: Site[] = Array.from({ length: 14 }, (_, i) => {
      const n = String(i).padStart(2, "0");
      return { url: `https://cap${n}.example.com/`, mode: "feed", feedUrl: `https://cap${n}.example.com/feed` };
    });
    const replies: Record<string, Reply> = {};
    for (const [i, site] of sites.entries()) replies[site.feedUrl as string] = xml(smallFeed(i));
    const calls = mockWeb(replies);
    const id = await account([ACTIVE_BASE], sites);
    // Rows sorted between them: another spelling of cap00 (an upper-case
    // host sorts first, so it is the one kept), a refused one, and a fragment.
    await followMany(id, [
      { url: "https://CAP00.example.com/", mode: "feed", feedUrl: "https://cap00.example.com/feed" },
      { url: "https://cap00.example.com/#top", mode: "feed", feedUrl: "https://cap00.example.com/feed#x" },
      { url: "https://cap01.example.com:8443/", mode: "feed", feedUrl: "https://cap01.example.com/feed" },
    ]);

    const first = await morningRefresh(env, NOW_MS);
    expect(first).toMatchObject({ sites: MAX_SITES_PER_RUN, refreshed: MAX_SITES_PER_RUN, invalid: 1 });
    expect(calls.sort()).toEqual(sites.slice(0, 12).map((site) => site.feedUrl as string).sort());
    // 17 rows in order: CAP00, cap00, cap00#top, cap01, cap01:8443, cap02 ... cap11 is the 15th.
    expect(await env.CACHE.get(REFRESH_CURSOR_KEY)).toBe("15");

    calls.length = 0;
    const second = await morningRefresh(env, NOW_MS + 30 * 60_000);
    expect(calls.sort()).toEqual([sites[12]?.feedUrl, sites[13]?.feedUrl].sort());
    expect(second).toMatchObject({ sites: 2, invalid: 0 });
    expect(await env.CACHE.get(REFRESH_CURSOR_KEY)).toBe("0");
  });

  it(`a block of refused rows longer than one scan (${MAX_SCAN_CHUNKS} x ${SCAN_CHUNK_ROWS} rows) still moves the cursor, and the site after it is reached on the next run`, async () => {
    const rowsRead = MAX_SCAN_CHUNKS * SCAN_CHUNK_ROWS;
    const good: Site = { url: "https://zz-good.example.com/", mode: "feed", feedUrl: "https://zz-good.example.com/feed" };
    const calls = mockWeb({ [good.feedUrl as string]: xml(smallFeed(1)) });
    // Twelve subscribed accounts of 50 http rows each: 600 refused rows.
    for (let a = 0; a < 12; a += 1) {
      const id = await account([ACTIVE_BASE], []);
      await followMany(
        id,
        Array.from({ length: 50 }, (_, n) => ({ url: `http://junk-${String(a).padStart(2, "0")}-${String(n).padStart(2, "0")}.example.com/`, mode: "links", feedUrl: null })),
      );
    }
    await account([ACTIVE_BASE], [good]);

    const first = await morningRefresh(env, NOW_MS);
    expect(calls).toEqual([]);
    expect(first).toMatchObject({ sites: 0, invalid: rowsRead });
    expect(await env.CACHE.get(REFRESH_CURSOR_KEY)).toBe(String(rowsRead));

    const second = await morningRefresh(env, NOW_MS + 30 * 60_000);
    expect(calls).toEqual([good.feedUrl]);
    expect(second).toMatchObject({ sites: 1, refreshed: 1, invalid: 600 - rowsRead });
    expect(await env.CACHE.get(REFRESH_CURSOR_KEY)).toBe("0");
  });

  it("reads the site list at most MAX_SCAN_CHUNKS + 1 times a run", async () => {
    mockWeb({});
    for (let a = 0; a < 12; a += 1) {
      const id = await account([ACTIVE_BASE], []);
      await followMany(
        id,
        Array.from({ length: 50 }, (_, n) => ({ url: `http://junk-${String(a).padStart(2, "0")}-${String(n).padStart(2, "0")}.example.com/`, mode: "links", feedUrl: null })),
      );
    }
    // A cursor past the end costs one more read from the start.
    await env.CACHE.put(REFRESH_CURSOR_KEY, "5000");
    let reads = 0;
    const db = new Proxy(env.DB, {
      get(target, property) {
        if (property === "prepare") {
          return (sql: string) => {
            if (sql.includes("FROM sync_sites")) reads += 1;
            return target.prepare(sql);
          };
        }
        const value = Reflect.get(target, property);
        return typeof value === "function" ? value.bind(target) : value;
      },
    });
    await morningRefresh({ DB: db, CACHE: env.CACHE }, NOW_MS);
    expect(reads).toBe(MAX_SCAN_CHUNKS + 1);
  });

  it("a site not started before the run's time runs out is deferred, and the cursor has already moved on", async () => {
    const sites: Site[] = Array.from({ length: 14 }, (_, i) => {
      const n = String(i).padStart(2, "0");
      return { url: `https://cap${n}.example.com/`, mode: "feed", feedUrl: `https://cap${n}.example.com/feed` };
    });
    // The budget is measured with performance.now (the fake timers fake only
    // Date). The first answer moves that clock past the budget, so the sites
    // already started finish and none is started after it. The clock moves
    // after a turn of the event loop, as a real answer comes: the first
    // REFRESH_CONCURRENCY sites have all started by then.
    let clock = 1000;
    vi.spyOn(performance, "now").mockImplementation(() => clock);
    const calls: string[] = [];
    vi.spyOn(globalThis, "fetch").mockImplementation(async (input, init) => {
      const request = new Request(input, init);
      calls.push(request.url);
      await new Promise((resolve) => setTimeout(resolve, 0));
      clock += RUN_BUDGET_MS;
      const index = sites.findIndex((site) => site.feedUrl === request.url);
      if (index < 0) throw new Error("Unexpected outbound request");
      return new Response(smallFeed(index), { headers: { "content-type": "application/xml" } });
    });
    await account([ACTIVE_BASE], sites);
    const logs = captureLogs();

    const summary = await morningRefresh(env, NOW_MS);

    // REFRESH_CONCURRENCY sites start at once, before any request; the rest of the run's 12 wait.
    expect(summary).toEqual({ sites: 12, refreshed: REFRESH_CONCURRENCY, notCached: 0, failed: 0, invalid: 0, deferred: 12 - REFRESH_CONCURRENCY });
    expect(calls.sort()).toEqual(sites.slice(0, REFRESH_CONCURRENCY).map((site) => site.feedUrl as string).sort());
    expect(logs).toContain(`morning-refresh: 12 sites, ${REFRESH_CONCURRENCY} refreshed, 0 not cached, 0 failed, 0 invalid, ${12 - REFRESH_CONCURRENCY} deferred`);
    // Deferred sites are left to a later run's turn: the cursor was moved before any fetch.
    expect(await env.CACHE.get(REFRESH_CURSOR_KEY)).toBe("12");
  });
});

describe("expired AI-use marks", () => {
  const addMark = (id: string, expiresAt: number) => env.DB.prepare("INSERT INTO ai_search_marks (id, expires_at) VALUES (?, ?)").bind(id, expiresAt).run();
  const markIds = async () => (await env.DB.prepare("SELECT id FROM ai_search_marks ORDER BY id").all<{ id: string }>()).results.map((row) => row.id);

  beforeEach(async () => {
    await env.DB.prepare("DELETE FROM ai_search_marks").run();
  });

  it("the scheduled run deletes marks whose expiry is not later than now, and keeps the rest", async () => {
    const calls = mockWeb(web);
    await addMark("a-expired-yesterday", NOW_MS - DAY);
    await addMark("b-expires-now", NOW_MS);
    await addMark("c-expires-in-a-millisecond", NOW_MS + 1);
    await addMark("d-expires-tomorrow", NOW_MS + DAY);
    const logs = captureLogs();

    const ctx = createExecutionContext();
    await worker.scheduled(createScheduledController({ scheduledTime: NOW }), env, ctx);
    await waitOnExecutionContext(ctx);

    expect(await markIds()).toEqual(["c-expires-in-a-millisecond", "d-expires-tomorrow"]);
    expect(logs).toContain("morning-refresh: 2 expired use marks cleared");
    expect(calls).toEqual([]); // no subscribers here, and the delete calls nothing
  });

  it("removes nothing with a clock it cannot trust", async () => {
    await addMark("a", NOW_MS - DAY);
    captureLogs();
    for (const clock of [Number.NaN, 0, Math.floor(NOW_MS / 1000), NOW_MS + 0.5]) {
      expect(await clearExpiredUseMarks(env.DB, clock)).toBeNull();
    }
    expect(await markIds()).toEqual(["a"]);
  });

  it("runs before the site refresh, and a failing delete does not stop the refresh after it", async () => {
    const calls = mockWeb(web);
    await account([ACTIVE_BASE], [NEWS]);
    const logs = captureLogs();
    // A database that refuses only statements naming ai_search_marks.
    const db = new Proxy(env.DB, {
      get(target, property) {
        if (property === "prepare") {
          return (sql: string) => {
            if (sql.includes("ai_search_marks")) throw new Error("D1_ERROR: no such table secret-225");
            return target.prepare(sql);
          };
        }
        const value = Reflect.get(target, property);
        return typeof value === "function" ? value.bind(target) : value;
      },
    });
    const ctx = createExecutionContext();
    await expect(worker.scheduled(createScheduledController({ scheduledTime: NOW }), { ...env, DB: db } as unknown as CloudflareBindings, ctx)).resolves.toBeUndefined();
    await waitOnExecutionContext(ctx);
    expect(calls).toEqual([NEWS.feedUrl]);
    expect(logs[0]).toBe("morning-refresh: use marks not cleared");
    expect(logs).toContain("morning-refresh: 1 sites, 1 refreshed, 0 not cached, 0 failed, 0 invalid, 0 deferred");
    expect(logs.join("\n")).not.toContain("secret-225");
  });
});

describe("failures never stop the run", () => {
  it("a site that errors or cannot be reached does not stop the others", async () => {
    const calls = mockWeb({
      [NEWS.feedUrl]: () => new Response("busy", { status: 503 }),
      [WORLD.url]: html(links),
      // BLOG is not in the table: the stub throws, as a network failure.
    });
    await account([ACTIVE_BASE], [NEWS, WORLD, BLOG]);
    const summary = await morningRefresh(env, NOW_MS);
    expect(calls.sort()).toEqual([BLOG.feedUrl, NEWS.feedUrl, WORLD.url].sort());
    expect(summary).toMatchObject({ sites: 3, refreshed: 1, failed: 2 });
    expect(await kvKeys()).toContain(await siteCacheKey(source(WORLD)));
    expect(await kvKeys()).not.toContain(await siteCacheKey(source(NEWS)));
  });

  it("an unreadable database ends the run quietly: fixed line, no error text, no fetch", async () => {
    const calls = mockWeb(web);
    const logs = captureLogs();
    const brokenDb = {
      prepare() {
        throw new Error("D1_ERROR: user-225-secret https://news.example.com/science/");
      },
    } as unknown as D1Database;
    const ctx = createExecutionContext();
    await expect(worker.scheduled(createScheduledController({ scheduledTime: NOW }), { ...env, DB: brokenDb } as unknown as CloudflareBindings, ctx)).resolves.toBeUndefined();
    await waitOnExecutionContext(ctx);
    expect(calls).toEqual([]);
    expect(logs).toEqual(["morning-refresh: use marks not cleared", "morning-refresh: site list unreadable"]);
  });

  it("a KV store that fails every call still lets the run finish", async () => {
    const calls = mockWeb(web);
    await account([ACTIVE_BASE], [NEWS, WORLD]);
    const logs = captureLogs();
    const brokenCache = {
      get: () => Promise.reject(new Error("KV down")),
      put: () => Promise.reject(new Error("KV down")),
      list: () => Promise.reject(new Error("KV down")),
      delete: () => Promise.reject(new Error("KV down")),
    } as unknown as KVNamespace;
    const summary = await morningRefresh({ DB: env.DB, CACHE: brokenCache }, NOW_MS);
    expect(calls.sort()).toEqual([NEWS.feedUrl, WORLD.url].sort());
    // NEWS is all dated (no first-seen record), so it was read and only the write failed; WORLD's record could not be read, so it is not cached.
    expect(summary).toMatchObject({ sites: 2, refreshed: 0, notCached: 2, failed: 0 });
    expect(logs).toContain("morning-refresh: cursor read failed");
    expect(logs.join("\n")).not.toContain("KV down");
  });

  it("a page fetched with too many redirects is one failed site", async () => {
    const hop = (to: string): Reply => () => new Response(null, { status: 302, headers: { location: to } });
    const calls = mockWeb({
      ...web,
      [BLOG.feedUrl]: hop("https://blog.example.org/a"),
      "https://blog.example.org/a": hop("https://blog.example.org/b"),
      "https://blog.example.org/b": hop("https://blog.example.org/c"),
      "https://blog.example.org/c": hop("https://blog.example.org/d"),
    });
    await account([ACTIVE_BASE], [BLOG, NEWS]);
    const summary = await morningRefresh(env, NOW_MS);
    // One site costs at most 4 outside requests (3 redirects followed).
    expect(calls.filter((url) => url.startsWith("https://blog.example.org/")).length).toBe(4);
    expect(summary).toMatchObject({ sites: 2, refreshed: 1, failed: 1 });
  });
});
