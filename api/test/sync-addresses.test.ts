import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { app, openAPIConfig } from "../src/app.ts";
import { account as accountTable, entitlements, session, syncCalendarLinks, syncSavedItems, syncSites, syncState, user, verification } from "../src/db/schema.ts";
import { uuidV5 } from "../src/lib/sync-ids.ts";
import { startWorker } from "./start-worker.ts";
import { account, call, db, resetLimiter, setUpWorld } from "./sync-world.ts";

startWorker();
setUpWorld();

// The sync routes' address rules (task 235): a followed site's page and feed
// addresses are https only (the feed route and the morning refresh read
// nothing else); a saved article's link stays http or https and a calendar
// link https, http or webcal. The patterns carry no flags, so the spec's
// pattern strings are the rule as written (before, a trailing "/i" inside the
// string made them match nothing).

const T0 = Date.UTC(2026, 10, 1, 12, 0, 0);

beforeEach(async () => {
  await db().delete(syncCalendarLinks);
  await db().delete(syncSites);
  await db().delete(syncSavedItems);
  await db().delete(syncState);
  await db().delete(entitlements);
  await db().delete(verification);
  await db().delete(session);
  await db().delete(accountTable);
  await db().delete(user);
  resetLimiter();
});

afterEach(() => {
  vi.restoreAllMocks();
});

async function site(url: string, updatedAt: number, extra: Record<string, unknown> = {}) {
  return { id: await uuidV5(url), updatedAt, url, title: "Example News", category: "News", mode: "feed", feedUrl: "https://news.example.com/feed", createdAt: T0, ...extra };
}
async function saved(link: string, updatedAt: number) {
  return {
    id: await uuidV5(link),
    updatedAt,
    link,
    title: "A telescope sees first light",
    source: "Example News",
    published: T0,
    dateSource: "published",
    excerpt: null,
    category: "Space",
    notes: "",
    savedAt: T0,
    origin: "site",
    interest: null,
  };
}
const calendar = (url: string, updatedAt: number) => ({ id: crypto.randomUUID(), updatedAt, name: "Family", url, createdAt: T0 });
const status = async (path: string, bearer: string, row: unknown) => (await call("POST", path, bearer, { rows: [row] })).status;

/** Each address with whether a site, a saved article and a calendar link accept it. */
const VECTORS: [string, { site: boolean; saved: boolean; calendar: boolean }][] = [
  ["https://news.example.com/", { site: true, saved: true, calendar: true }],
  ["HTTPS://news.example.com/", { site: true, saved: true, calendar: true }],
  ["Https://news.example.com/a?b=c", { site: true, saved: true, calendar: true }],
  ["http://news.example.com/", { site: false, saved: true, calendar: true }],
  ["HTTP://news.example.com/", { site: false, saved: true, calendar: true }],
  ["webcal://calendar.example.com/a.ics", { site: false, saved: false, calendar: true }],
  ["WEBCAL://calendar.example.com/a.ics", { site: false, saved: false, calendar: true }],
  ["webcals://calendar.example.com/a.ics", { site: false, saved: false, calendar: false }],
  ["ftp://news.example.com/", { site: false, saved: false, calendar: false }],
  ["https:/news.example.com/", { site: false, saved: false, calendar: false }],
  ["https://", { site: false, saved: false, calendar: false }],
  ["https://news.example.com/a b", { site: false, saved: false, calendar: false }],
  ["news.example.com", { site: false, saved: false, calendar: false }],
];

describe("address rules on the sync routes (task 235)", () => {
  it("a site's url and feedUrl are https only, in any case; a saved link and a calendar link keep their schemes", async () => {
    const { bearer } = await account();
    let clock = T0;
    for (const [address, expected] of VECTORS) {
      const label = JSON.stringify(address);
      expect(await status("/v1/sync/sites", bearer, await site(address, ++clock)), `site url ${label}`).toBe(expected.site ? 200 : 400);
      expect(await status("/v1/sync/sites", bearer, await site("https://feed-test.example.com/", ++clock, { feedUrl: address })), `feedUrl ${label}`).toBe(expected.site ? 200 : 400);
      expect(await status("/v1/sync/saved-items", bearer, await saved(address, ++clock)), `saved link ${label}`).toBe(expected.saved ? 200 : 400);
      expect(await status("/v1/sync/calendar-links", bearer, calendar(address, ++clock)), `calendar link ${label}`).toBe(expected.calendar ? 200 : 400);
    }
  });

  it("an http site already stored can still be deleted (a deletion carries no address), and is still pulled", async () => {
    const { bearer, userId } = await account();
    const url = "http://plain.example.com/";
    const id = await uuidV5(url);
    // Stored before this rule (written straight into D1).
    await db().insert(syncSites).values({ userId, id, updatedAt: T0, deletedAt: null, revision: 1, changedAt: T0, url, title: "Plain", category: "News", mode: "links", feedUrl: null, createdAt: T0 });
    const before = await call("GET", "/v1/sync/sites?cursor=0", bearer);
    expect(((await before.json()) as { rows: { url: string }[] }).rows.map((row) => row.url)).toEqual([url]);
    // Editing it is refused; deleting it is not.
    expect(await status("/v1/sync/sites", bearer, await site(url, T0 + 1, { mode: "links", feedUrl: null }))).toBe(400);
    const response = await call("POST", "/v1/sync/sites", bearer, { rows: [{ id, updatedAt: T0 + 2, deleted: true }] });
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ results: [{ id, outcome: "applied", updatedAt: T0 + 2 }] });
    const [row] = await db().select().from(syncSites);
    expect(row).toMatchObject({ id, url: null, deletedAt: T0 + 2 });
  });
});

describe("the spec's patterns (task 235)", () => {
  type Schema = { pattern?: unknown; properties?: Record<string, Schema>; [key: string]: unknown };
  const document = app.getOpenAPIDocument(openAPIConfig) as unknown as { components: { schemas: Record<string, Schema> } };

  /** Every `pattern` string anywhere in the document, with where it is. */
  function patterns(value: unknown, path: string, out: [string, string][]): [string, string][] {
    if (Array.isArray(value)) value.forEach((entry, index) => patterns(entry, `${path}[${index}]`, out));
    else if (value && typeof value === "object") {
      for (const [key, entry] of Object.entries(value)) {
        if (key === "pattern" && typeof entry === "string") out.push([path, entry]);
        else patterns(entry, `${path}.${key}`, out);
      }
    }
    return out;
  }

  it("no pattern in the spec carries a regex flag suffix, and every one compiles", () => {
    const all = patterns(document, "$", []);
    expect(all.length).toBeGreaterThan(10);
    for (const [path, pattern] of all) {
      expect(pattern, path).not.toMatch(/\/[dgimsuvy]+$/);
      expect(() => new RegExp(pattern), path).not.toThrow();
    }
  });

  it("the sync address patterns in the spec agree with the routes over the same vectors", () => {
    const schemas = document.components.schemas;
    const pattern = (schema: string, property: string) => {
      const value = schemas[schema]?.properties?.[property]?.pattern;
      expect(typeof value, `${schema}.${property}`).toBe("string");
      return new RegExp(value as string);
    };
    const fields = [
      [pattern("SyncSiteChange", "url"), "site"],
      [pattern("SyncSiteChange", "feedUrl"), "site"],
      [pattern("SyncSavedItemChange", "link"), "saved"],
      [pattern("SyncCalendarLinkChange", "url"), "calendar"],
    ] as const;
    for (const [address, expected] of VECTORS) {
      for (const [regex, kind] of fields) expect(regex.test(address), `${kind} ${JSON.stringify(address)}`).toBe(expected[kind]);
    }
  });
});
