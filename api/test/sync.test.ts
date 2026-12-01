import { env } from "cloudflare:workers";
import { eq } from "drizzle-orm";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import {
  account as accountTable,
  entitlements,
  session,
  syncCalendarLinks,
  syncListItems,
  syncListenLinks,
  syncSavedItems,
  syncSettings,
  syncEpoch,
  syncSites,
  syncState,
  user,
  verification,
} from "../src/db/schema.ts";
import { aiSearchAllowed } from "../src/lib/ai-gate.ts";
import { refreshFromApple } from "../src/lib/apple-recheck.ts";
import { TRANSACTION_ID_NOT_FOUND, appStoreConfig } from "../src/lib/appstore.ts";
import { AI_SUBSCRIPTION_PRODUCT_ID, ENTITLEMENT_UNAVAILABLE, SUBSCRIPTION_REQUIRED, isActive, recordVerifiedSubscription } from "../src/lib/entitlements.ts";
import { SYNC_ID_NAMESPACE, STARTER_LIST_ITEM_IDS, STARTER_SITE_IDS, STARTER_UPDATED_AT, uuidV5 } from "../src/lib/sync-ids.ts";
import { MAX_PULL_PAGE_BYTES, SYNC_TABLES, TOMBSTONE_MAX_AGE_MS } from "../src/lib/sync-store.ts";
import { rowsWithinBudget } from "../src/routes/sync.ts";
import { startWorker } from "./start-worker.ts";
import { BUNDLE_ID, DAY, HOUR, MINUTE, account, appleAnswer, bindings, call, db, insertRow, perUser, resetLimiter, setUpWorld, stubApple } from "./sync-world.ts";

startWorker();
setUpWorld();

// Sync (task 222): every route needs a session and an active subscription of
// either tier; every row is the session account's own; last writer wins by the
// phone's time, held to the server's clock; deletions are tombstones; pulls
// page by the server's revision; calendar links are encrypted at rest.

beforeEach(async () => {
  await db().delete(syncCalendarLinks);
  await db().delete(syncSites);
  await db().delete(syncSavedItems);
  await db().delete(syncListItems);
  await db().delete(syncListenLinks);
  await db().delete(syncSettings);
  await db().delete(syncState);
  await db().delete(syncEpoch);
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

const SECRET_LINK = "https://calendar.google.com/calendar/ical/someone%40gmail.com/private-0123456789abcdef0123456789abcdef/basic.ics";
const T0 = Date.UTC(2026, 10, 1, 12, 0, 0);

const uuid = () => crypto.randomUUID();

function link(id: string, updatedAt: number, extra: Record<string, unknown> = {}) {
  return { id, updatedAt, name: "Family", url: SECRET_LINK, createdAt: T0, ...extra };
}
async function site(url: string, updatedAt: number, extra: Record<string, unknown> = {}) {
  return { id: await uuidV5(url), updatedAt, url, title: "Example News", category: "News", mode: "feed", feedUrl: `${url}feed`, createdAt: T0, ...extra };
}
async function saved(articleLink: string, updatedAt: number, extra: Record<string, unknown> = {}) {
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
    ...extra,
  };
}
function item(id: string, updatedAt: number, extra: Record<string, unknown> = {}) {
  return { id, updatedAt, kind: "do", title: "Go outside", isDone: false, createdAt: T0, ...extra };
}
const tombstone = (id: string, updatedAt: number) => ({ id, updatedAt, deleted: true });

type Page = { rows: Record<string, unknown>[]; cursor: string; more: boolean; reset: boolean; resetReason: string | null; epoch: string };

async function push(path: string, bearer: string, rows: unknown[], envBindings = bindings()) {
  const response = await call("POST", path, bearer, { rows }, envBindings);
  return { status: response.status, body: (await response.json()) as { results: { id: string; outcome: string }[] } & { error?: string } };
}
async function pull(path: string, bearer: string, cursor = "0", limit?: number, envBindings = bindings()) {
  const query = `?cursor=${cursor}${limit ? `&limit=${limit}` : ""}`;
  const response = await call("GET", `${path}${query}`, bearer, undefined, envBindings);
  return { status: response.status, body: (await response.json()) as Page & { error?: string }, response };
}

const PATHS = ["/v1/sync/settings", "/v1/sync/calendar-links", "/v1/sync/sites", "/v1/sync/saved-items", "/v1/sync/list-items", "/v1/sync/listen-links"] as const;

/** A valid push body for each path. */
async function validBody(path: (typeof PATHS)[number]): Promise<unknown> {
  switch (path) {
    case "/v1/sync/settings":
      return { zip: { value: "10001", updatedAt: T0 } };
    case "/v1/sync/calendar-links":
      return { rows: [link(uuid(), T0)] };
    case "/v1/sync/sites":
      return { rows: [await site("https://news.example.com/", T0)] };
    case "/v1/sync/saved-items":
      return { rows: [await saved("https://news.example.com/a", T0)] };
    case "/v1/sync/list-items":
      return { rows: [item(uuid(), T0)] };
    case "/v1/sync/listen-links": {
      const canonical = "UCGq-a57w-aPwyi3pW7XLiHw";
      return { rows: [{ id: await uuidV5(canonical), updatedAt: T0, kind: "youtube_channel", canonical, opensIn: null, name: "The Diary Of A CEO", createdAt: T0 }] };
    }
  }
}

// ───────────────────────── the gate ─────────────────────────

describe("the gate: session, then an active subscription of either tier", () => {
  it("refuses every route without a session (401), even with a bad body", async () => {
    for (const path of PATHS) {
      for (const [method, body] of [["GET", undefined], ["POST", await validBody(path)], ["POST", "{not json"], ["POST", { rows: "nope" }]] as const) {
        const response = await call(method, path, null, body);
        expect(response.status, `${method} ${path}`).toBe(401);
        expect(await response.json()).toEqual({ error: "unauthorized", message: "Sign in again" });
        expect(response.headers.get("cache-control")).toBe("no-store");
      }
    }
  });

  it("refuses every route with a session but no subscription, and with an expired, billing-retry, grace-period, revoked or upgraded one (403), and stores nothing", async () => {
    const closed: Record<string, unknown>[] = [
      {},
      { state: "expired", expiresAt: Date.now() - DAY },
      { state: "billing_retry", expiresAt: Date.now() - HOUR },
      { state: "grace_period", expiresAt: Date.now() + DAY },
      { state: "revoked", revokedAt: Date.now() - HOUR },
      { state: "active", revokedAt: Date.now() - HOUR },
      { state: "upgraded" },
      { productId: "technology.artisan.other" },
    ];
    for (const shape of closed) {
      const { bearer, userId } = await account(null);
      if (Object.keys(shape).length > 0) await insertRow(userId, shape);
      const outbound = stubApple();
      for (const path of PATHS) {
        for (const method of ["GET", "POST"] as const) {
          const response = await call(method, path, bearer, method === "POST" ? await validBody(path) : undefined);
          expect(response.status, `${JSON.stringify(shape)} ${method} ${path}`).toBe(403);
          expect(await response.json()).toEqual(SUBSCRIPTION_REQUIRED);
          expect(response.headers.get("cache-control")).toBe("no-store");
        }
      }
      // Closed rows cost no call to Apple.
      expect(outbound.appleCalls).toEqual([]);
      outbound.spy.mockRestore();
    }
    expect(await db().select().from(syncListItems)).toEqual([]);
    expect(await db().select().from(syncSettings)).toEqual([]);
    expect(await db().select().from(syncState)).toEqual([]);
  });

  it("lets either tier through (base and AI): sync needs no AI plan", async () => {
    for (const productId of [undefined, AI_SUBSCRIPTION_PRODUCT_ID]) {
      const { bearer } = await account(productId ? { productId } : {});
      for (const path of PATHS) {
        expect((await call("POST", path, bearer, await validBody(path))).status, path).toBe(200);
        expect((await call("GET", path, bearer)).status, path).toBe(200);
      }
    }
  });

  it("answers 503 entitlement_unavailable when the subscription cannot be read, and stores nothing", async () => {
    const { bearer } = await account();
    const real = env.DB;
    const broken = new Proxy(real, {
      get(target, property) {
        if (property === "prepare") {
          return (query: string) => {
            if (!/entitlements/i.test(query)) return target.prepare(query);
            throw new Error("D1_ERROR: simulated failure");
          };
        }
        const value = Reflect.get(target, property, target);
        return typeof value === "function" ? value.bind(target) : value;
      },
    });
    const errors = vi.spyOn(console, "error").mockImplementation(() => {});
    for (const path of PATHS) {
      const response = await call("POST", path, bearer, await validBody(path), bindings({ DB: broken }));
      expect(response.status, path).toBe(503);
      expect(await response.json()).toEqual(ENTITLEMENT_UNAVAILABLE);
    }
    expect(await db().select().from(syncState)).toEqual([]);
    expect(errors.mock.calls.flat().join(" ")).not.toContain(bearer);
  });
});

describe("a row that looks lapsed is re-checked with Apple before sync refuses", () => {
  // State active, no revocation, expiry passed, not confirmed since: a lost renewal notification.
  const lapsedShape = () => ({ state: "active", expiresAt: Date.now() - HOUR, confirmedAt: Date.now() - 2 * HOUR });

  it("lets a payer through when Apple says the subscription renewed, asking once with the per-account limiter", async () => {
    const { bearer, userId, row } = await account(lapsedShape());
    const outbound = stubApple((id) => appleAnswer({ originalTransactionId: id, expiresAt: Date.now() + 30 * DAY }));
    const response = await call("POST", "/v1/sync/list-items", bearer, await validBody("/v1/sync/list-items"));
    expect(response.status).toBe(200);
    expect(outbound.appleCalls).toEqual([row!.originalTransactionId]);
    expect(perUser.keys).toEqual([`user:${userId}`]);
    const [stored] = await db().select().from(entitlements).where(eq(entitlements.userId, userId));
    expect(stored!.expiresAt).toBeGreaterThan(Date.now());
    // Now confirmed after its new expiry is set: the next request asks nothing.
    expect((await call("GET", "/v1/sync/list-items", bearer)).status).toBe(200);
    expect(outbound.appleCalls).toHaveLength(1);
    expect(outbound.problems).toEqual([]);
  });

  it("refuses 403 when Apple says it expired, and does not ask again", async () => {
    const { bearer } = await account(lapsedShape());
    const outbound = stubApple((id) => appleAnswer({ originalTransactionId: id, status: 2, expiresAt: Date.now() - HOUR }));
    const first = await call("GET", "/v1/sync/sites", bearer);
    expect(first.status).toBe(403);
    expect(await first.json()).toEqual(SUBSCRIPTION_REQUIRED);
    expect((await call("GET", "/v1/sync/sites", bearer)).status).toBe(403);
    expect(outbound.appleCalls).toHaveLength(1);
  });

  it("answers 503 (unknown, not a lapse) when Apple cannot be reached, the account's budget is spent, or the App Store secrets are missing", async () => {
    const { bearer } = await account(lapsedShape());
    vi.spyOn(console, "error").mockImplementation(() => {});
    vi.spyOn(console, "warn").mockImplementation(() => {});
    const outbound = stubApple(() => new Response("down", { status: 503 }));
    let response = await call("GET", "/v1/sync/sites", bearer);
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual(ENTITLEMENT_UNAVAILABLE);
    expect(outbound.appleCalls.length).toBeGreaterThan(0);

    perUser.mode = "refuse";
    const before = outbound.appleCalls.length;
    response = await call("GET", "/v1/sync/sites", bearer);
    expect(response.status).toBe(503);
    expect(outbound.appleCalls.length).toBe(before);

    perUser.mode = "allow";
    response = await call("GET", "/v1/sync/sites", bearer, undefined, bindings({ APPSTORE_KEY: undefined }));
    expect(response.status).toBe(503);
    expect(await db().select().from(syncState)).toEqual([]);
  });

  // Apple's TransactionIdNotFoundError, from both hosts when it does not know the ID.
  const appleNotFound = () => new Response(JSON.stringify({ errorCode: TRANSACTION_ID_NOT_FOUND, errorMessage: "Transaction id not found." }), { status: 404 });

  it("when Apple does not know a lapsed-looking row: 403, and the next request asks Apple nothing; only the confirmation time moves (task 233)", async () => {
    vi.spyOn(console, "error").mockImplementation(() => {});
    const { bearer, userId, row } = await account(lapsedShape());
    const outbound = stubApple(() => appleNotFound());
    const first = await call("GET", "/v1/sync/sites", bearer);
    expect(first.status).toBe(403);
    expect(await first.json()).toEqual(SUBSCRIPTION_REQUIRED);
    const asked = outbound.appleCalls.length;
    expect(asked).toBeGreaterThan(0);
    expect(perUser.keys).toEqual([`user:${userId}`]);
    const [stored] = await db().select().from(entitlements).where(eq(entitlements.userId, userId));
    expect(stored).toEqual({ ...row!, confirmedAt: stored!.confirmedAt });
    expect(stored!.confirmedAt!).toBeGreaterThan(row!.expiresAt!);
    // Every later request: 403 with no call to Apple and nothing spent from the account's budget.
    for (const path of PATHS) expect((await call("GET", path, bearer)).status, path).toBe(403);
    expect(outbound.appleCalls).toHaveLength(asked);
    expect(perUser.keys).toHaveLength(1);
    // The AI gate does not ask about it either, and refuses it as a lapse (403), not as unknown (503).
    expect(await aiSearchAllowed(bindings(), userId, Date.now())).toEqual({ allowed: false, refusal: { status: 403, body: SUBSCRIPTION_REQUIRED } });
    expect(outbound.appleCalls).toHaveLength(asked);
  });

  it("stamps on Apple's other explicit answer too: 400 InvalidTransactionIdError (4000006) (task 233)", async () => {
    vi.spyOn(console, "error").mockImplementation(() => {});
    const { bearer } = await account(lapsedShape());
    const outbound = stubApple(() => new Response(JSON.stringify({ errorCode: 4000006, errorMessage: "Invalid transaction id." }), { status: 400 }));
    expect((await call("GET", "/v1/sync/sites", bearer)).status).toBe(403);
    expect((await call("GET", "/v1/sync/sites", bearer)).status).toBe(403);
    expect(outbound.appleCalls).toHaveLength(1);
  });

  // Answers that do not say "I do not know this ID": nothing is stamped, and every request answers 503 and asks again.
  const notStamping: [string, (id: string) => Response][] = [
    ["an answer about this app that leaves the row out", () => appleAnswer({ originalTransactionId: "2000000999999999" })],
    ["an answer with empty data", () => new Response(JSON.stringify({ environment: "Production", bundleId: BUNDLE_ID, data: [] }), { status: 200 })],
    ["an answer with no data key", () => new Response(JSON.stringify({ environment: "Production", bundleId: BUNDLE_ID }), { status: 200 })],
    ["a group with no lastTransactions", () => new Response(JSON.stringify({ environment: "Production", bundleId: BUNDLE_ID, data: [{ subscriptionGroupIdentifier: "21000001" }] }), { status: 200 })],
    ["an answer the record refuses: a product this API does not know", (id) => appleAnswer({ originalTransactionId: id, productId: "technology.artisan.seasign.lifetime", expiresAt: Date.now() + 30 * DAY })],
    ["a renewal signed more than 5 minutes ahead of this clock", (id) => appleAnswer({ originalTransactionId: id, expiresAt: Date.now() + 30 * DAY, signedAt: Date.now() + 10 * MINUTE })],
    ["a 404 without Apple's error code", () => new Response("", { status: 404 })],
  ];
  it.each(notStamping)("does not stamp on %s: 503 each time, asked again, the row unchanged (task 233)", async (_name, answer) => {
    vi.spyOn(console, "error").mockImplementation(() => {});
    vi.spyOn(console, "warn").mockImplementation(() => {});
    const { bearer, userId, row } = await account(lapsedShape());
    const outbound = stubApple(answer);
    expect((await call("GET", "/v1/sync/sites", bearer)).status).toBe(503);
    expect((await call("GET", "/v1/sync/sites", bearer)).status).toBe(503);
    expect(outbound.appleCalls).toHaveLength(2);
    expect((await db().select().from(entitlements).where(eq(entitlements.userId, userId)))[0]).toEqual(row);
  });

  it("a stamp lapses after 24 hours: the row is asked about again, and a payer stamped by mistake gets back in (task 233)", async () => {
    vi.spyOn(console, "error").mockImplementation(() => {});
    // A row stamped 23 hours ago (its expiry three days back): 403, Apple not asked.
    const { bearer, userId, row } = await account({ state: "active", expiresAt: Date.now() - 3 * DAY, confirmedAt: Date.now() - 23 * HOUR });
    let renewed = false;
    const outbound = stubApple((id) => (renewed ? appleAnswer({ originalTransactionId: id, expiresAt: Date.now() + 30 * DAY }) : appleNotFound()));
    expect((await call("GET", "/v1/sync/sites", bearer)).status).toBe(403);
    expect(outbound.appleCalls).toEqual([]);
    // 25 hours old: asked again; Apple still does not know it, so it is stamped afresh (403, then no call).
    await db().update(entitlements).set({ confirmedAt: Date.now() - 25 * HOUR }).where(eq(entitlements.originalTransactionId, row!.originalTransactionId));
    expect((await call("GET", "/v1/sync/sites", bearer)).status).toBe(403);
    expect(outbound.appleCalls).toEqual([row!.originalTransactionId]);
    const [restamped] = await db().select().from(entitlements).where(eq(entitlements.userId, userId));
    expect(restamped!.confirmedAt!).toBeGreaterThan(Date.now() - MINUTE);
    expect((await call("GET", "/v1/sync/sites", bearer)).status).toBe(403);
    expect(outbound.appleCalls).toHaveLength(1);
    // A day later Apple knows it and says it renewed: in again.
    await db().update(entitlements).set({ confirmedAt: Date.now() - 25 * HOUR }).where(eq(entitlements.originalTransactionId, row!.originalTransactionId));
    renewed = true;
    expect((await call("GET", "/v1/sync/sites", bearer)).status).toBe(200);
    expect(outbound.appleCalls).toHaveLength(2);
  });

  it("the AI gate asks again about a stamped row once the stamp is an hour old (task 233)", async () => {
    vi.spyOn(console, "error").mockImplementation(() => {});
    const { userId, row } = await account({ productId: AI_SUBSCRIPTION_PRODUCT_ID, state: "active", expiresAt: Date.now() - 3 * DAY, confirmedAt: Date.now() - 2 * HOUR });
    const outbound = stubApple((id) => appleAnswer({ originalTransactionId: id, productId: AI_SUBSCRIPTION_PRODUCT_ID, expiresAt: Date.now() + 30 * DAY }));
    expect(await aiSearchAllowed(bindings(), userId, Date.now())).toEqual({ allowed: true });
    expect(outbound.appleCalls).toEqual([row!.originalTransactionId]);
  });

  it("probe: the AI gate's clock behind a stamp made exactly at the expiry is never allowed (503); at the expiry itself the row is stamped and refused 403 (task 233)", async () => {
    vi.spyOn(console, "error").mockImplementation(() => {});
    vi.spyOn(console, "warn").mockImplementation(() => {});
    const expiry = Date.now() - 10_000;
    const { userId, row } = await account({ productId: AI_SUBSCRIPTION_PRODUCT_ID, state: "active", expiresAt: expiry, confirmedAt: expiry - 2 * HOUR });
    const outbound = stubApple(() => appleNotFound());
    // The re-check runs with its clock exactly at the expiry: the expiry equals now, so the row grants nothing and is stamped at that instant.
    expect(await refreshFromApple(db(), appStoreConfig(bindings()), userId, expiry, { confirmedBefore: expiry })).toEqual({ outcome: "unavailable" });
    const [stamped] = await db().select().from(entitlements).where(eq(entitlements.userId, userId));
    expect(stamped).toEqual({ ...row!, confirmedAt: expiry });
    expect(isActive(stamped!, expiry)).toBe(false);
    expect(await aiSearchAllowed(bindings(), userId, expiry)).toEqual({ allowed: false, refusal: { status: 403, body: SUBSCRIPTION_REQUIRED } });
    // A clock 1 ms, 1 s and 60 s behind the stamp: the row reads as active there, but the stamp is not a confirmation within [now - 1 hour, now].
    const asked = outbound.appleCalls.length;
    for (const behind of [1, 1000, 60_000]) {
      expect(await aiSearchAllowed(bindings(), userId, expiry - behind), `${behind} ms behind`).toEqual({ allowed: false, refusal: { status: 503, body: ENTITLEMENT_UNAVAILABLE } });
    }
    expect(outbound.appleCalls).toHaveLength(asked);
  });

  it("probe: a link racing the Apple call wins; the stamp writes nothing (task 233)", async () => {
    vi.spyOn(console, "error").mockImplementation(() => {});
    for (const closing of [false, true]) {
      const { bearer, userId, row } = await account(lapsedShape());
      const linkNow = Date.now() - 5_000;
      const facts = closing
        ? { state: "expired" as const, expiresAt: Date.now() - HOUR }
        : { state: "active" as const, expiresAt: Date.now() + 30 * DAY };
      const outbound = stubApple(async () => {
        // While Apple is being asked, the link route records a newer answer for the row.
        const recorded = await recordVerifiedSubscription(
          db(),
          userId,
          { originalTransactionId: row!.originalTransactionId, productId: row!.productId, environment: "Production", ...facts, revokedAt: null, signedAt: linkNow },
          linkNow,
        );
        expect(recorded.outcome).toBe("stored");
        return appleNotFound();
      });
      const response = await call("GET", "/v1/sync/sites", bearer);
      expect(response.status, `closing ${closing}`).toBe(closing ? 403 : 200);
      expect(outbound.appleCalls).toHaveLength(1);
      const [stored] = await db().select().from(entitlements).where(eq(entitlements.userId, userId));
      // Exactly what the link wrote: the stamp's compare-and-set saw a new signedAt (and, for the renewal, an active row) and wrote nothing.
      expect(stored).toMatchObject({ state: facts.state, expiresAt: facts.expiresAt, signedAt: linkNow, confirmedAt: linkNow });
      outbound.spy.mockRestore();
    }
  });

  it("a later answer from Apple, through the link route's record, makes the row active again (task 233)", async () => {
    vi.spyOn(console, "error").mockImplementation(() => {});
    const { bearer, userId, row } = await account(lapsedShape());
    stubApple(() => appleNotFound());
    expect((await call("GET", "/v1/sync/sites", bearer)).status).toBe(403);
    const now = Date.now();
    const recorded = await recordVerifiedSubscription(
      db(),
      userId,
      { originalTransactionId: row!.originalTransactionId, productId: row!.productId, environment: "Production", state: "active", expiresAt: now + 30 * DAY, revokedAt: null, signedAt: now },
      now,
    );
    expect(recorded.outcome).toBe("stored");
    expect((await call("GET", "/v1/sync/sites", bearer)).status).toBe(200);
  });

  it("when Apple cannot answer (failing, budget spent, secrets missing), 503 and the row is left exactly as it was (task 233)", async () => {
    vi.spyOn(console, "error").mockImplementation(() => {});
    vi.spyOn(console, "warn").mockImplementation(() => {});
    const { bearer, userId, row } = await account(lapsedShape());
    stubApple(() => new Response("down", { status: 503 }));
    const unchanged = async () => expect((await db().select().from(entitlements).where(eq(entitlements.userId, userId)))[0]).toEqual(row);
    expect((await call("GET", "/v1/sync/sites", bearer)).status).toBe(503);
    await unchanged();
    perUser.mode = "refuse";
    expect((await call("GET", "/v1/sync/sites", bearer)).status).toBe(503);
    await unchanged();
    perUser.mode = "allow";
    expect((await call("GET", "/v1/sync/sites", bearer, undefined, bindings({ APPSTORE_KEY: undefined }))).status).toBe(503);
    await unchanged();
  });

  it("never stamps an unexpired active row Apple does not know: the AI gate still refuses it as unknown and its confirmation time stays (task 233)", async () => {
    vi.spyOn(console, "error").mockImplementation(() => {});
    vi.spyOn(console, "warn").mockImplementation(() => {});
    const { userId, row } = await account({ productId: AI_SUBSCRIPTION_PRODUCT_ID, confirmedAt: Date.now() - 2 * HOUR });
    const outbound = stubApple(() => appleNotFound());
    expect(await aiSearchAllowed(bindings(), userId, Date.now())).toEqual({ allowed: false, refusal: { status: 503, body: ENTITLEMENT_UNAVAILABLE } });
    expect(outbound.appleCalls.length).toBeGreaterThan(0);
    const [stored] = await db().select().from(entitlements).where(eq(entitlements.userId, userId));
    expect(stored).toEqual(row);
  });

  it("a confirmed AI row beside a lapsed-looking row Apple does not know: AI search and sync still pass (task 233)", async () => {
    vi.spyOn(console, "error").mockImplementation(() => {});
    const { bearer, userId } = await account({ productId: AI_SUBSCRIPTION_PRODUCT_ID });
    const dead = await insertRow(userId, lapsedShape());
    const outbound = stubApple(() => appleNotFound());
    expect(await aiSearchAllowed(bindings(), userId, Date.now())).toEqual({ allowed: true });
    expect(outbound.appleCalls).toEqual([dead.originalTransactionId]);
    expect((await call("GET", "/v1/sync/sites", bearer)).status).toBe(200);
    // Stamped: asked once, not on every AI search.
    expect(await aiSearchAllowed(bindings(), userId, Date.now())).toEqual({ allowed: true });
    expect(outbound.appleCalls).toHaveLength(1);
  });

  it("asks Apple nothing for an account with an active row beside a lapsed-looking one", async () => {
    const { bearer, userId } = await account();
    await insertRow(userId, lapsedShape());
    const outbound = stubApple();
    expect((await call("GET", "/v1/sync/sites", bearer)).status).toBe(200);
    expect(outbound.appleCalls).toEqual([]);
  });

  it("asks Apple nothing for an account with no rows", async () => {
    const { bearer } = await account(null);
    const outbound = stubApple();
    expect((await call("GET", "/v1/sync/sites", bearer)).status).toBe(403);
    expect(outbound.appleCalls).toEqual([]);
  });
});

// ───────────────────────── one account never touches another's rows ─────────────────────────

describe("isolation: rows are scoped by the session's user ID", () => {
  it("user B cannot read, overwrite or delete user A's rows by their IDs", async () => {
    const a = await account();
    const b = await account();
    const linkId = uuid();
    const itemId = uuid();
    const aSite = await site("https://news.example.com/", T0);
    const aSaved = await saved("https://news.example.com/a", T0);
    expect((await push("/v1/sync/calendar-links", a.bearer, [link(linkId, T0)])).status).toBe(200);
    expect((await push("/v1/sync/list-items", a.bearer, [item(itemId, T0)])).status).toBe(200);
    expect((await push("/v1/sync/sites", a.bearer, [aSite])).status).toBe(200);
    expect((await push("/v1/sync/saved-items", a.bearer, [aSaved])).status).toBe(200);
    expect((await call("POST", "/v1/sync/settings", a.bearer, { zip: { value: "10001", updatedAt: T0 } })).status).toBe(200);

    // B reads: nothing of A's, from any cursor.
    for (const path of PATHS.slice(1)) {
      for (const cursor of ["0", "1", "2", "2.0"]) {
        const page = await pull(path, b.bearer, cursor);
        expect(page.status).toBe(200);
        expect(page.body.rows, `${path} ${cursor}`).toEqual([]);
      }
    }
    expect(await (await call("GET", "/v1/sync/settings", b.bearer)).json()).toEqual({ epoch: "0" });

    // B writes newer versions under A's IDs: they become B's own rows; A's are untouched.
    const later = T0 + HOUR;
    await push("/v1/sync/calendar-links", b.bearer, [link(linkId, later, { name: "B's", url: "https://evil.example.com/b.ics" })]);
    await push("/v1/sync/list-items", b.bearer, [item(itemId, later, { title: "B's" })]);
    await push("/v1/sync/sites", b.bearer, [{ ...aSite, updatedAt: later, title: "B's" }]);
    await push("/v1/sync/saved-items", b.bearer, [{ ...aSaved, updatedAt: later, notes: "B's" }]);
    await call("POST", "/v1/sync/settings", b.bearer, { zip: { value: "90210", updatedAt: later } });
    // And deletes them.
    const muchLater = T0 + 2 * HOUR;
    for (const [path, id] of [
      ["/v1/sync/calendar-links", linkId],
      ["/v1/sync/list-items", itemId],
      ["/v1/sync/sites", aSite.id],
      ["/v1/sync/saved-items", aSaved.id],
    ] as const) {
      expect((await push(path, b.bearer, [tombstone(id, muchLater)])).body.results).toEqual([{ id, outcome: "applied", updatedAt: muchLater }]);
    }

    // A still has its own rows, as written.
    const aLinks = await pull("/v1/sync/calendar-links", a.bearer);
    expect(aLinks.body.rows).toEqual([{ id: linkId, updatedAt: T0, deleted: false, name: "Family", url: SECRET_LINK, createdAt: T0 }]);
    expect((await pull("/v1/sync/list-items", a.bearer)).body.rows).toEqual([{ id: itemId, updatedAt: T0, deleted: false, kind: "do", title: "Go outside", isDone: false, createdAt: T0 }]);
    expect((await pull("/v1/sync/sites", a.bearer)).body.rows[0]).toMatchObject({ id: aSite.id, title: "Example News", deleted: false });
    expect((await pull("/v1/sync/saved-items", a.bearer)).body.rows[0]).toMatchObject({ id: aSaved.id, notes: "read later", deleted: false });
    expect(await (await call("GET", "/v1/sync/settings", a.bearer)).json()).toEqual({ zip: { value: "10001", updatedAt: T0 }, epoch: "0" });

    // B sees only its own tombstones.
    const bLinks = await pull("/v1/sync/calendar-links", b.bearer);
    expect(bLinks.body.rows).toEqual([{ id: linkId, updatedAt: muchLater, deleted: true, name: null, url: null, createdAt: null }]);
    // Each account's rows are its own in D1.
    const rows = await db().select().from(syncCalendarLinks);
    expect(rows.map((row) => row.userId).sort()).toEqual([a.userId, b.userId].sort());
  });

  it("a starter row has the same ID in every account and stays separate per account", async () => {
    const a = await account();
    const b = await account();
    await push("/v1/sync/list-items", a.bearer, [item(STARTER_LIST_ITEM_IDS.goOutside, STARTER_UPDATED_AT)]);
    await push("/v1/sync/list-items", b.bearer, [item(STARTER_LIST_ITEM_IDS.goOutside, STARTER_UPDATED_AT)]);
    await push("/v1/sync/list-items", b.bearer, [item(STARTER_LIST_ITEM_IDS.goOutside, T0, { isDone: true })]);
    expect((await pull("/v1/sync/list-items", a.bearer)).body.rows[0]).toMatchObject({ isDone: false });
    expect((await pull("/v1/sync/list-items", b.bearer)).body.rows[0]).toMatchObject({ isDone: true });
  });

  it("every row goes with the user when the user is deleted (cascade)", async () => {
    const a = await account();
    const b = await account();
    for (const who of [a, b]) {
      await push("/v1/sync/calendar-links", who.bearer, [link(uuid(), T0)]);
      await push("/v1/sync/list-items", who.bearer, [item(uuid(), T0)]);
      await push("/v1/sync/sites", who.bearer, [await site("https://news.example.com/", T0)]);
      await push("/v1/sync/saved-items", who.bearer, [await saved("https://news.example.com/a", T0)]);
      await call("POST", "/v1/sync/settings", who.bearer, { zip: { value: "10001", updatedAt: T0 } });
    }
    await db().delete(user).where(eq(user.id, a.userId));
    for (const table of [syncCalendarLinks, syncListItems, syncSites, syncSavedItems, syncSettings, syncState]) {
      const rows = (await db().select().from(table)) as { userId: string }[];
      expect(rows.length).toBeGreaterThan(0);
      expect(rows.every((row) => row.userId === b.userId)).toBe(true);
    }
  });
});

// ───────────────────────── the merge rule ─────────────────────────

describe("merge: last writer wins by the phone's time; deletions are tombstones", () => {
  it("a newer change wins, an older or equal one is stale and leaves the row", async () => {
    const { bearer } = await account();
    const id = uuid();
    expect((await push("/v1/sync/list-items", bearer, [item(id, T0, { title: "one" })])).body.results).toEqual([{ id, outcome: "applied", updatedAt: T0 }]);
    expect((await push("/v1/sync/list-items", bearer, [item(id, T0 + 10, { title: "two" })])).body.results).toEqual([{ id, outcome: "applied", updatedAt: T0 + 10 }]);
    expect((await push("/v1/sync/list-items", bearer, [item(id, T0 + 5, { title: "late but older" })])).body.results).toEqual([{ id, outcome: "stale", updatedAt: T0 + 10 }]);
    expect((await push("/v1/sync/list-items", bearer, [item(id, T0 + 10, { title: "same time" })])).body.results).toEqual([{ id, outcome: "stale", updatedAt: T0 + 10 }]);
    expect((await pull("/v1/sync/list-items", bearer)).body.rows[0]).toMatchObject({ title: "two", updatedAt: T0 + 10 });
  });

  it("a deletion wins a tie with a live row; a live row never beats a tombstone of the same time", async () => {
    const { bearer } = await account();
    const id = uuid();
    await push("/v1/sync/list-items", bearer, [item(id, T0)]);
    expect((await push("/v1/sync/list-items", bearer, [tombstone(id, T0)])).body.results).toEqual([{ id, outcome: "applied", updatedAt: T0 }]);
    expect((await push("/v1/sync/list-items", bearer, [item(id, T0)])).body.results).toEqual([{ id, outcome: "stale", updatedAt: T0 }]);
    expect((await pull("/v1/sync/list-items", bearer)).body.rows).toEqual([{ id, updatedAt: T0, deleted: true, kind: null, title: null, isDone: null, createdAt: null }]);
    // A later edit brings it back (re-adding after a delete on another phone).
    expect((await push("/v1/sync/list-items", bearer, [item(id, T0 + 1, { title: "back" })])).body.results).toEqual([{ id, outcome: "applied", updatedAt: T0 + 1 }]);
    expect((await pull("/v1/sync/list-items", bearer)).body.rows[0]).toMatchObject({ deleted: false, title: "back" });
  });

  it("a tombstone erases the content in D1, the calendar link's ciphertext included", async () => {
    const { bearer, userId } = await account();
    const id = uuid();
    await push("/v1/sync/calendar-links", bearer, [link(id, T0)]);
    await push("/v1/sync/calendar-links", bearer, [tombstone(id, T0 + 1)]);
    const [row] = await db().select().from(syncCalendarLinks).where(eq(syncCalendarLinks.userId, userId));
    expect(row).toMatchObject({ id, deletedAt: T0 + 1, name: null, urlCiphertext: null, createdAt: null });
  });

  it("a deletion of a row the server never had is kept, so a starter removed before sign-in stays removed", async () => {
    const { bearer } = await account();
    const id = STARTER_LIST_ITEM_IDS.concertTickets;
    expect((await push("/v1/sync/list-items", bearer, [tombstone(id, T0)])).body.results).toEqual([{ id, outcome: "applied", updatedAt: T0 }]);
    // A second phone's fresh seed carries the starter time and loses.
    expect((await push("/v1/sync/list-items", bearer, [item(id, STARTER_UPDATED_AT, { kind: "get", title: "Concert tickets" })])).body.results).toEqual([{ id, outcome: "stale", updatedAt: T0 }]);
    expect((await pull("/v1/sync/list-items", bearer)).body.rows[0]).toMatchObject({ id, deleted: true });
  });

  it("holds a phone's time to the server's clock, so a clock running ahead cannot pin a row", async () => {
    const { bearer } = await account();
    const id = uuid();
    const before = Date.now();
    const yearAhead = before + 365 * DAY;
    await push("/v1/sync/list-items", bearer, [item(id, yearAhead, { title: "from the future" })]);
    const stored = (await pull("/v1/sync/list-items", bearer)).body.rows[0]!;
    expect(stored.updatedAt as number).toBeGreaterThanOrEqual(before);
    expect(stored.updatedAt as number).toBeLessThanOrEqual(Date.now());
    // A real change made a little later on another phone still wins.
    await new Promise((resolve) => setTimeout(resolve, 5));
    expect((await push("/v1/sync/list-items", bearer, [item(id, Date.now(), { title: "now" })])).body.results[0]!.outcome).toBe("applied");
  });

  it("answers each pushed row with the time it stored, held to the server's clock, the time the next pull returns (task 241 round 2)", async () => {
    const { bearer } = await account();
    const id = uuid();
    const deletedId = uuid();
    // A phone whose clock runs 10 minutes ahead.
    const ahead = Date.now() + 10 * MINUTE;
    const before = Date.now();
    const answer = await push("/v1/sync/list-items", bearer, [item(id, ahead, { title: "from a phone ahead" }), tombstone(deletedId, ahead)]);
    const after = Date.now();
    expect(answer.status).toBe(200);
    const [live, deletion] = answer.body.results as { id: string; outcome: string; updatedAt?: number }[];
    for (const result of [live!, deletion!]) {
      expect(result.outcome).toBe("applied");
      expect(result.updatedAt).toBeGreaterThanOrEqual(before);
      expect(result.updatedAt).toBeLessThanOrEqual(after);
      expect(result.updatedAt).toBeLessThan(ahead);
    }
    const pulled = (await pull("/v1/sync/list-items", bearer)).body.rows;
    expect(pulled.find((row) => row.id === id)?.updatedAt).toBe(live!.updatedAt);
    expect(pulled.find((row) => row.id === deletedId)?.updatedAt).toBe(deletion!.updatedAt);
    // Stale: the time the server holds, not the time sent.
    const stale = await push("/v1/sync/list-items", bearer, [item(id, T0, { title: "older" })]);
    expect(stale.body.results).toEqual([{ id, outcome: "stale", updatedAt: live!.updatedAt }]);
    // A phone behind the server: stored as sent.
    expect((await push("/v1/sync/list-items", bearer, [item(uuid(), T0 + 7)])).body.results[0]).toMatchObject({ outcome: "applied", updatedAt: T0 + 7 });
  });

  it("leaves the time out for limit_reached (nothing of the push was stored for that row)", async () => {
    const { bearer } = await account();
    const cap = SYNC_TABLES.calendarLinks.cap;
    const ids = Array.from({ length: cap + 1 }, () => uuid());
    const answer = await push("/v1/sync/calendar-links", bearer, ids.map((id) => link(id, T0)));
    const last = answer.body.results.at(-1) as Record<string, unknown>;
    expect(last).toEqual({ id: ids.at(-1), outcome: "limit_reached" });
    expect(answer.body.results.slice(0, cap).every((result) => (result as { updatedAt?: number }).updatedAt === T0)).toBe(true);
  });

  it("answers each pushed setting with the time it stored, held to the server's clock (task 241 round 2)", async () => {
    const { bearer } = await account();
    const ahead = Date.now() + 10 * MINUTE;
    const before = Date.now();
    const first = (await (await call("POST", "/v1/sync/settings", bearer, { zip: { value: "10001", updatedAt: ahead } })).json()) as { results: { key: string; outcome: string; updatedAt: number }[] };
    const after = Date.now();
    const stored = first.results[0]!;
    expect(stored.outcome).toBe("applied");
    expect(stored.updatedAt).toBeGreaterThanOrEqual(before);
    expect(stored.updatedAt).toBeLessThanOrEqual(after);
    const pulled = (await (await call("GET", "/v1/sync/settings", bearer)).json()) as { zip: { updatedAt: number } };
    expect(pulled.zip.updatedAt).toBe(stored.updatedAt);
    const stale = await call("POST", "/v1/sync/settings", bearer, { zip: { value: "94110", updatedAt: T0 }, hudHue: { value: 10, updatedAt: T0 } });
    expect(await stale.json()).toEqual({ results: [{ key: "zip", outcome: "stale", updatedAt: stored.updatedAt }, { key: "hudHue", outcome: "applied", updatedAt: T0 }] });
  });

  it("pulls follow the server's order of writes: a late push with an early time still reaches a phone that pulled before", async () => {
    const { bearer } = await account();
    await push("/v1/sync/list-items", bearer, [item(uuid(), T0 + DAY, { title: "recent" })]);
    const first = await pull("/v1/sync/list-items", bearer);
    expect(first.body.rows).toHaveLength(1);
    // A phone that was offline pushes a change made earlier.
    const offlineId = uuid();
    await push("/v1/sync/list-items", bearer, [item(offlineId, T0, { title: "made offline" })]);
    const next = await pull("/v1/sync/list-items", bearer, first.body.cursor);
    expect(next.body.rows.map((row) => row.id)).toEqual([offlineId]);
    // Nothing new: the cursor stays.
    const idle = await pull("/v1/sync/list-items", bearer, next.body.cursor);
    expect(idle.body).toEqual({ rows: [], cursor: next.body.cursor, more: false, reset: false, resetReason: null, epoch: "0" });
  });

  it("pages with limit, cursor and more", async () => {
    const { bearer } = await account();
    const rows = Array.from({ length: 7 }, (_, i) => item(uuid(), T0 + i, { title: `line ${i}` }));
    await push("/v1/sync/list-items", bearer, rows);
    const seen: string[] = [];
    let cursor = "0";
    for (let guard = 0; guard < 10; guard++) {
      const page = await pull("/v1/sync/list-items", bearer, cursor, 3);
      seen.push(...page.body.rows.map((row) => String(row.id)));
      cursor = page.body.cursor;
      if (!page.body.more) break;
    }
    expect(seen).toEqual(rows.map((row) => row.id));
  });

  it("answers reset to a cursor ahead of anything the account has written", async () => {
    const { bearer } = await account();
    // Only a restore lowers an account's counter below a cursor (task 241).
    expect((await pull("/v1/sync/sites", bearer, "5")).body).toEqual({ rows: [], cursor: "0", more: false, reset: true, resetReason: "restored", epoch: "0" });
    await push("/v1/sync/sites", bearer, [await site("https://news.example.com/", T0)]);
    expect((await pull("/v1/sync/sites", bearer, "999.0")).body).toMatchObject({ reset: true, resetReason: "restored" });
    expect((await pull("/v1/sync/sites", bearer, "999.0.0")).body).toMatchObject({ reset: true, resetReason: "restored" });
  });

  it("drops tombstones past the table's limit, oldest first, and resets a cursor older than the dropped ones", async () => {
    const { bearer, userId } = await account();
    const cap = SYNC_TABLES.calendarLinks.cap;
    // A phone pulls early on.
    const early = await pull("/v1/sync/calendar-links", bearer);
    await push("/v1/sync/calendar-links", bearer, [link(uuid(), T0)]);
    const afterFirst = await pull("/v1/sync/calendar-links", bearer, early.body.cursor);
    // cap + 3 deletions of rows the server never had.
    const ids = Array.from({ length: cap + 3 }, () => uuid());
    await push("/v1/sync/calendar-links", bearer, ids.map((id, i) => tombstone(id, T0 + i)));
    const dead = (await db().select().from(syncCalendarLinks).where(eq(syncCalendarLinks.userId, userId))).filter((row) => row.deletedAt !== null);
    expect(dead).toHaveLength(cap);
    expect(dead.map((row) => row.id).sort()).toEqual(ids.slice(3).sort());
    const [state] = await db().select().from(syncState).where(eq(syncState.userId, userId));
    expect(state!.calendarLinksFloor).toBeGreaterThan(Number(afterFirst.body.cursor.split(".")[0]));
    // The phone that pulled before the dropped tombstones must start again.
    expect((await pull("/v1/sync/calendar-links", bearer, afterFirst.body.cursor)).body).toMatchObject({ reset: true, resetReason: "tombstones_dropped", cursor: "0" });
    // From 0 it gets the live row and the kept tombstones.
    const full = await pull("/v1/sync/calendar-links", bearer, "0", 200);
    expect(full.body.reset).toBe(false);
    expect(full.body.rows.filter((row) => row.deleted === false)).toHaveLength(1);
    // Other tables' cursors are not affected.
    expect(state!.listItemsFloor).toBe(0);
  });

  it("a pull from \"0\" after tombstones were dropped runs to the end over many pages, and its last cursor holds", async () => {
    const { bearer } = await account();
    const live = [item(uuid(), T0, { title: "a" }), item(uuid(), T0, { title: "b" }), item(uuid(), T0, { title: "c" })];
    await push("/v1/sync/list-items", bearer, live);
    const old = uuid();
    await push("/v1/sync/list-items", bearer, [tombstone(old, T0)]);
    await env.DB.prepare("UPDATE sync_list_items SET changed_at = ?1 WHERE id = ?2").bind(Date.now() - TOMBSTONE_MAX_AGE_MS - MINUTE, old).run();
    // The purging push applies nothing (stale), so no row is newer than the dropped tombstone.
    expect((await push("/v1/sync/list-items", bearer, [{ ...live[0]!, updatedAt: T0 - 1 }])).body.results[0]!.outcome).toBe("stale");
    const seen: string[] = [];
    let cursor = "0";
    for (let guard = 0; guard < 10; guard++) {
      const page = await pull("/v1/sync/list-items", bearer, cursor, 2);
      expect(page.body.reset, `page ${guard}`).toBe(false);
      seen.push(...page.body.rows.map((row) => String(row.id)));
      cursor = page.body.cursor;
      if (!page.body.more) break;
    }
    expect(seen.sort()).toEqual(live.map((row) => row.id).sort());
    // The last cursor sits below the floor, and the next pull continues it.
    expect((await pull("/v1/sync/list-items", bearer, cursor)).body).toEqual({ rows: [], cursor, more: false, reset: false, resetReason: null, epoch: "0" });
    // A cursor without the floor (or with an older one) is reset.
    expect((await pull("/v1/sync/list-items", bearer, cursor.split(".")[0])).body).toMatchObject({ reset: true, resetReason: "tombstones_dropped" });
  });

  it("drops tombstones older than 90 days at the next push", async () => {
    const { bearer, userId } = await account();
    const old = uuid();
    await push("/v1/sync/list-items", bearer, [tombstone(old, T0)]);
    await env.DB.prepare("UPDATE sync_list_items SET changed_at = ?1 WHERE id = ?2").bind(Date.now() - TOMBSTONE_MAX_AGE_MS - MINUTE, old).run();
    await push("/v1/sync/list-items", bearer, [item(uuid(), T0)]);
    const rows = await db().select().from(syncListItems).where(eq(syncListItems.userId, userId));
    expect(rows.map((row) => row.id)).not.toContain(old);
  });
});

describe("on a lapse sync pauses and the server keeps the rows", () => {
  it("refuses while lapsed, and gives the same rows back after a renewal", async () => {
    const { bearer, userId, row } = await account();
    const id = uuid();
    await push("/v1/sync/list-items", bearer, [item(id, T0, { title: "kept" })]);
    await push("/v1/sync/calendar-links", bearer, [link(id, T0)]);
    await db().update(entitlements).set({ state: "expired", expiresAt: Date.now() - HOUR }).where(eq(entitlements.originalTransactionId, row!.originalTransactionId));
    for (const path of PATHS) expect((await call("GET", path, bearer)).status, path).toBe(403);
    expect((await call("POST", "/v1/sync/list-items", bearer, { rows: [tombstone(id, T0 + 1)] })).status).toBe(403);
    expect(await db().select().from(syncListItems).where(eq(syncListItems.userId, userId))).toHaveLength(1);
    await db().update(entitlements).set({ state: "active", expiresAt: Date.now() + DAY }).where(eq(entitlements.originalTransactionId, row!.originalTransactionId));
    expect((await pull("/v1/sync/list-items", bearer)).body.rows).toEqual([{ id, updatedAt: T0, deleted: false, kind: "do", title: "kept", isDone: false, createdAt: T0 }]);
    expect((await pull("/v1/sync/calendar-links", bearer)).body.rows[0]).toMatchObject({ id, url: SECRET_LINK, deleted: false });
  });
});

// ───────────────────────── bounds ─────────────────────────

describe("bounds", () => {
  it("refuses a new live row past the table's limit, on its own; edits and deletions at the limit still apply", async () => {
    const { bearer } = await account();
    const cap = SYNC_TABLES.calendarLinks.cap;
    const ids = Array.from({ length: cap + 2 }, () => uuid());
    const first = await push("/v1/sync/calendar-links", bearer, ids.map((id) => link(id, T0)));
    expect(first.status).toBe(200);
    expect(first.body.results.map((result) => result.outcome)).toEqual([...Array(cap).fill("applied"), "limit_reached", "limit_reached"]);
    // An edit of a row at the limit applies.
    expect((await push("/v1/sync/calendar-links", bearer, [link(ids[0]!, T0 + 1, { name: "Work" })])).body.results[0]!.outcome).toBe("applied");
    // A deletion frees a place; a tombstone at the limit cannot be revived past it.
    await push("/v1/sync/calendar-links", bearer, [tombstone(ids[1]!, T0 + 2)]);
    const again = await push("/v1/sync/calendar-links", bearer, [link(ids[cap]!, T0 + 3), link(ids[cap + 1]!, T0 + 3)]);
    expect(again.body.results.map((result) => result.outcome)).toEqual(["applied", "limit_reached"]);
    expect((await push("/v1/sync/calendar-links", bearer, [link(ids[1]!, T0 + 4)])).body.results[0]!.outcome).toBe("limit_reached");
    const live = (await pull("/v1/sync/calendar-links", bearer)).body.rows.filter((row) => row.deleted === false);
    expect(live).toHaveLength(cap);
  });

  it("holds the limit when pushes race: the count is inside each insert", async () => {
    const { bearer } = await account();
    const cap = SYNC_TABLES.calendarLinks.cap;
    const batches = Array.from({ length: 4 }, () => Array.from({ length: 5 }, () => link(uuid(), T0)));
    const answers = await Promise.all(batches.map((rows) => push("/v1/sync/calendar-links", bearer, rows)));
    const applied = answers.flatMap((answer) => answer.body.results).filter((result) => result.outcome === "applied");
    expect(applied).toHaveLength(cap);
    expect((await pull("/v1/sync/calendar-links", bearer)).body.rows).toHaveLength(cap);
  });

  it("holds the site limit (50) the same way", async () => {
    const { bearer } = await account();
    const rows = await Promise.all(Array.from({ length: 51 }, (_, i) => site(`https://site${i}.example.com/`, T0, { feedUrl: null, mode: "links" })));
    const result = await push("/v1/sync/sites", bearer, rows);
    expect(result.body.results.filter((r) => r.outcome === "applied")).toHaveLength(50);
    expect(result.body.results.at(-1)!.outcome).toBe("limit_reached");
  });

  it("refuses bad bodies with a fixed 400 and stores nothing", async () => {
    const { bearer } = await account();
    const id = uuid();
    const longText = "x".repeat(1001);
    const cases: [string, unknown][] = [
      ["/v1/sync/list-items", {}],
      ["/v1/sync/list-items", { rows: [] }],
      ["/v1/sync/list-items", { rows: Array.from({ length: 101 }, () => item(uuid(), T0)) }],
      ["/v1/sync/list-items", { rows: [item(id, T0), item(id.toUpperCase(), T0 + 1)] }],
      ["/v1/sync/list-items", { rows: [item(id, T0, { title: longText })] }],
      ["/v1/sync/list-items", { rows: [item(id, T0, { title: "" })] }],
      ["/v1/sync/list-items", { rows: [item(id, T0, { kind: "maybe" })] }],
      ["/v1/sync/list-items", { rows: [item(id, T0, { extra: 1 })] }],
      ["/v1/sync/list-items", { rows: [{ id, updatedAt: T0, title: "no kind" }] }],
      ["/v1/sync/list-items", { rows: [{ ...tombstone(id, T0), title: "content on a deletion" }] }],
      ["/v1/sync/list-items", { rows: [item("not-a-uuid", T0)] }],
      ["/v1/sync/list-items", { rows: [item(id, STARTER_UPDATED_AT - 1)] }],
      ["/v1/sync/list-items", { rows: [item(id, 1.5)] }],
      ["/v1/sync/list-items", { rows: [item(id, T0, { title: "bell\u0007" })] }],
      ["/v1/sync/calendar-links", { rows: [link(id, T0, { url: "ftp://calendar.example.com/a.ics" })] }],
      ["/v1/sync/calendar-links", { rows: [link(id, T0, { url: `https://calendar.example.com/${"a".repeat(2048)}` })] }],
      ["/v1/sync/calendar-links", { rows: [link(id, T0, { name: "" })] }],
      ["/v1/sync/sites", { rows: [{ ...(await site("https://news.example.com/", T0)), id }] }],
      ["/v1/sync/sites", { rows: [await site("http ://bad", T0)] }],
      ["/v1/sync/saved-items", { rows: [{ ...(await saved("https://news.example.com/a", T0)), id }] }],
      ["/v1/sync/saved-items", { rows: [await saved("https://news.example.com/a", T0, { notes: "n".repeat(4001) })] }],
      ["/v1/sync/settings", {}],
      ["/v1/sync/settings", { zip: { value: "1234", updatedAt: T0 } }],
      ["/v1/sync/settings", { voiceIdentifier: { value: "x", updatedAt: T0 } }],
      ["/v1/sync/settings", { hudHue: { value: 400, updatedAt: T0 } }],
      ["/v1/sync/settings", { aiMode: { value: "on", updatedAt: T0 } }],
      ["/v1/sync/settings", { aiInterests: { value: "tide pools\u200b", updatedAt: T0 } }],
      ["/v1/sync/settings", { aiSharingConfirmed: { value: true, updatedAt: T0 } }],
    ];
    for (const [path, body] of cases) {
      const response = await call("POST", path, bearer, body);
      expect(response.status, `${path} ${JSON.stringify(body).slice(0, 120)}`).toBe(400);
      expect(await response.json()).toEqual({ error: "invalid_request", message: "The sync request is not in the expected form" });
    }
    // Not JSON, or not sent as JSON.
    expect((await call("POST", "/v1/sync/list-items", bearer, "{nope")).status).toBe(400);
    expect((await call("POST", "/v1/sync/list-items", bearer, JSON.stringify({ rows: [item(id, T0)] }), bindings(), { "content-type": "text/plain" })).status).toBe(400);
    for (const query of ["?cursor=-1", "?cursor=abc", "?limit=0", "?limit=201", "?cursor=01", "?cursor=1.2.3.4", "?cursor=1.", "?cursor=1.01", "?cursor=1.2.03"]) {
      expect((await call("GET", `/v1/sync/list-items${query}`, bearer)).status, query).toBe(400);
    }
    for (const table of [syncListItems, syncCalendarLinks, syncSites, syncSavedItems, syncSettings]) expect(await db().select().from(table)).toEqual([]);
  });

  it("keeps the whole push inside the 64 KB body cap, though each row is within its own caps", async () => {
    const { bearer } = await account();
    const rows = await Promise.all(Array.from({ length: 20 }, (_, i) => saved(`https://news.example.com/${i}`, T0, { notes: "n".repeat(4000) })));
    // Each row alone is accepted...
    expect((await push("/v1/sync/saved-items", bearer, [rows[0]!])).status).toBe(200);
    await db().delete(syncSavedItems);
    // ...but twenty at the notes cap pass 64 KB.
    const response = await call("POST", "/v1/sync/saved-items", bearer, { rows });
    expect(response.status).toBe(400);
    expect(await db().select().from(syncSavedItems)).toEqual([]);
  });

  it("caps text near the phone's own limits, counted in UTF-16 units (task 233)", async () => {
    const { bearer } = await account();
    let clock = T0;
    const at = async (extra: Record<string, unknown>) => (await push("/v1/sync/saved-items", bearer, [await saved("https://news.example.com/caps", ++clock, extra)])).status;
    // Notes: the phone keeps 2000 characters; 4000 units pass (also 2000 emoji of two units each), 4001 do not.
    expect(await at({ notes: "n".repeat(4000) })).toBe(200);
    expect(await at({ notes: "\u{1F30A}".repeat(2000) })).toBe(200);
    expect(await at({ notes: "n".repeat(4001) })).toBe(400);
    // Title 300 characters on the phone: 600 units; source 120: 240; excerpt 600: 1200; category and interest: 200.
    expect(await at({ title: "t".repeat(600), source: "s".repeat(240), excerpt: "e".repeat(1200), category: "c".repeat(200), interest: "i".repeat(200), origin: "ai" })).toBe(200);
    for (const extra of [{ title: "t".repeat(601) }, { source: "s".repeat(241) }, { excerpt: "e".repeat(1201) }, { category: "c".repeat(201) }, { interest: "i".repeat(201) }]) {
      expect(await at(extra), Object.keys(extra)[0]).toBe(400);
    }
    // A site's title: 120 characters on the phone, 240 units.
    expect((await push("/v1/sync/sites", bearer, [await site("https://caps.example.com/", T0, { title: "t".repeat(240) })])).status).toBe(200);
    expect((await push("/v1/sync/sites", bearer, [await site("https://caps.example.com/", T0 + 1, { title: "t".repeat(241) })])).status).toBe(400);
  });

  it("counts astral characters (emoji) as two UTF-16 units against every text and address cap (task 241)", async () => {
    const { bearer } = await account();
    const wave = "\u{1F30A}"; // two UTF-16 units, one code point
    let clock = T0;
    const savedAt = async (extra: Record<string, unknown>, articleLink = "https://news.example.com/astral") =>
      (await push("/v1/sync/saved-items", bearer, [await saved(articleLink, ++clock, extra)])).status;
    // 2000 emoji and one letter: 2001 code points (Zod's own count) but 4001 units, over the notes cap.
    expect(await savedAt({ notes: `${wave.repeat(2000)}n` })).toBe(400);
    expect(await savedAt({ notes: wave.repeat(2000) })).toBe(200);
    expect(await savedAt({ title: wave.repeat(301) })).toBe(400);
    expect(await savedAt({ title: wave.repeat(300) })).toBe(200);
    expect((await push("/v1/sync/list-items", bearer, [item(uuid(), T0, { title: wave.repeat(501) })])).status).toBe(400);
    expect((await push("/v1/sync/list-items", bearer, [item(uuid(), T0, { title: wave.repeat(500) })])).status).toBe(200);
    expect((await push("/v1/sync/calendar-links", bearer, [link(uuid(), T0, { name: wave.repeat(101) })])).status).toBe(400);
    expect((await push("/v1/sync/sites", bearer, [await site("https://caps.example.com/", T0, { category: wave.repeat(51) })])).status).toBe(400);
    // An address: 25 ASCII units of prefix plus emoji, against 2048 units.
    const prefix = "https://news.example.com/";
    expect(await savedAt({}, prefix + wave.repeat(1012))).toBe(400); // 1037 code points, 2049 units
    expect(await savedAt({}, prefix + wave.repeat(1011))).toBe(200); // 2047 units
  });

  it("refuses hidden characters in text and addresses: C1 controls, line and paragraph separators, bidi controls, zero-width characters, lone surrogates (task 233)", async () => {
    const { bearer } = await account();
    const id = uuid();
    // U+200E and U+061C were here until task 235: the direction marks are now allowed in text (see the test after the next).
    const hidden = ["\u0085", "\u009b", "\u2028", "\u2029", "\u202e", "\u2066", "\u200b", "\u2060", "\ufeff", "\u00ad", "\ud800", "\udc00", "\u{E0041}", "\u200d", "\u200c"];
    for (const character of hidden) {
      const label = `U+${character.codePointAt(0)!.toString(16)}`;
      expect((await push("/v1/sync/list-items", bearer, [item(id, T0, { title: `go ${character} outside` })])).status, label).toBe(400);
      expect((await push("/v1/sync/saved-items", bearer, [await saved("https://news.example.com/h", T0, { notes: `note ${character}` })])).status, label).toBe(400);
      expect((await push("/v1/sync/calendar-links", bearer, [link(id, T0, { name: `Fam ${character} ily` })])).status, label).toBe(400);
      expect((await push("/v1/sync/sites", bearer, [await site("https://news.example.com/", T0, { title: `${character}News` })])).status, label).toBe(400);
    }
    // Addresses: no control, format, surrogate or separator character at all, joiners included.
    for (const character of ["\u0085", "\u200b", "\u200d", "\u202e", "\u2028", "\ufeff", "\ud800", "\u00a0", "\u3000"]) {
      const label = `U+${character.codePointAt(0)!.toString(16)}`;
      const url = `https://news.example.com/a${character}b`;
      expect((await push("/v1/sync/sites", bearer, [await site("https://news.example.com/", T0, { feedUrl: url })])).status, label).toBe(400);
      expect((await push("/v1/sync/sites", bearer, [await site(url, T0)])).status, label).toBe(400);
      expect((await push("/v1/sync/saved-items", bearer, [await saved(url, T0)])).status, label).toBe(400);
      expect((await push("/v1/sync/calendar-links", bearer, [link(id, T0, { url })])).status, label).toBe(400);
    }
    for (const table of [syncListItems, syncSavedItems, syncCalendarLinks, syncSites]) expect(await db().select().from(table)).toEqual([]);
    // Ordinary text passes: tab and line breaks, emoji ZWJ sequences, a subdivision flag, a joiner in Persian spelling, accents, CJK, nothing.
    const kept = [
      "line one\nline two\r\n\tindented",
      "family \u{1F469}\u200d\u{1F469}\u200d\u{1F467} and a heart on fire \u2764\ufe0f\u200d\u{1F525}",
      "England \u{1F3F4}\u{E0067}\u{E0062}\u{E0065}\u{E006E}\u{E0067}\u{E007F}",
      "\u0645\u06cc\u200c\u062e\u0648\u0627\u0647\u0645",
      "Cr\u00e8me br\u00fbl\u00e9e, \u6f22\u5b57",
      "",
    ];
    for (const [i, notes] of kept.entries()) {
      expect((await push("/v1/sync/saved-items", bearer, [await saved(`https://news.example.com/ok${i}`, T0, { notes })])).status, JSON.stringify(notes)).toBe(200);
    }
    expect((await pull("/v1/sync/saved-items", bearer)).body.rows.map((row) => row.notes)).toEqual(kept);
  });

  it("allows a joiner after a letter or mark whatever follows (Malayalam chillu, Persian ZWNJ before a space), and still refuses one with nothing or a space before it (task 233)", async () => {
    const { bearer } = await account();
    // Legacy Malayalam chillu: NA, VIRAMA, ZWJ, then a space, or the end of the text.
    const chillu = "\u0d28\u0d4d\u200d \u0d15";
    const chilluAtEnd = "\u0d28\u0d4d\u200d";
    // Persian: a ZWNJ at a word's end, before a space.
    const persian = "\u0645\u06cc\u200c \u0631";
    let clock = T0;
    for (const value of [chillu, chilluAtEnd, persian, `${persian}\u200c`]) {
      const label = JSON.stringify(value);
      expect((await push("/v1/sync/list-items", bearer, [item(uuid(), ++clock, { title: value })])).status, label).toBe(200);
      expect((await push("/v1/sync/saved-items", bearer, [await saved(`https://news.example.com/j${clock}`, ++clock, { notes: value, title: value })])).status, label).toBe(200);
      expect((await push("/v1/sync/calendar-links", bearer, [link(uuid(), ++clock, { name: value })])).status, label).toBe(200);
      expect((await push("/v1/sync/sites", bearer, [await site(`https://j${clock}.example.com/`, ++clock, { title: value })])).status, label).toBe(200);
    }
    expect((await pull("/v1/sync/list-items", bearer)).body.rows.map((row) => row.title)).toEqual([chillu, chilluAtEnd, persian, `${persian}\u200c`]);
    // Still refused: a joiner first, after a space, after a tab, after another joiner, or after a symbol with nothing text-like after it.
    for (const value of ["\u200dnews", "\u200cnews", "news \u200d", "news\t\u200c", "news\u200d\u200d", "\u0d28\u0d4d\u200d\u200d", "\u{1F30A}\u200d", "\u{1F30A}\u200d "]) {
      expect((await push("/v1/sync/list-items", bearer, [item(uuid(), ++clock, { title: value })])).status, JSON.stringify(value)).toBe(400);
    }
    // Addresses keep refusing every joiner, after a letter too.
    for (const character of ["\u200d", "\u200c"]) {
      expect((await push("/v1/sync/saved-items", bearer, [await saved(`https://news.example.com/a${character}`, ++clock)])).status).toBe(400);
    }
  });

  it("allows the direction marks LRM, RLM and ALM in every text field, and nowhere in an address (task 235)", async () => {
    const { bearer } = await account();
    const values = ["\u05e9\u05dc\u05d5\u05dd\u200f world", "\u200f\u05e2\u05d1\u05e8\u05d9\u05ea (Hebrew)", "Rahaf\u200e \u0645\u0639", "\u0661\u0662\u061c/\u0663", "\u200e"];
    let clock = T0;
    for (const value of values) {
      const label = JSON.stringify(value);
      expect((await push("/v1/sync/list-items", bearer, [item(uuid(), ++clock, { title: value })])).status, label).toBe(200);
      expect((await push("/v1/sync/saved-items", bearer, [await saved(`https://news.example.com/m${clock}`, ++clock, { notes: value, title: value, source: value, category: value })])).status, label).toBe(200);
      expect((await push("/v1/sync/calendar-links", bearer, [link(uuid(), ++clock, { name: value })])).status, label).toBe(200);
      expect((await push("/v1/sync/sites", bearer, [await site(`https://m${clock}.example.com/`, ++clock, { title: value, category: value })])).status, label).toBe(200);
    }
    expect((await call("POST", "/v1/sync/settings", bearer, { aiInterests: { value: "\u05d9\u05dd\u200f, tide pools", updatedAt: T0 } })).status).toBe(200);
    expect((await pull("/v1/sync/list-items", bearer)).body.rows.map((row) => row.title)).toEqual(values);
    // A joiner directly after a mark is still refused.
    for (const value of ["\u05e9\u05dc\u05d5\u05dd\u200f\u200d", "\u200e\u200cnews"]) {
      expect((await push("/v1/sync/list-items", bearer, [item(uuid(), ++clock, { title: value })])).status, JSON.stringify(value)).toBe(400);
    }
    // Addresses: no mark anywhere.
    for (const character of ["\u200e", "\u200f", "\u061c"]) {
      const url = `https://news.example.com/a${character}b`;
      expect((await push("/v1/sync/sites", bearer, [await site(url, ++clock)])).status).toBe(400);
      expect((await push("/v1/sync/sites", bearer, [await site("https://news.example.com/", ++clock, { feedUrl: url })])).status).toBe(400);
      expect((await push("/v1/sync/saved-items", bearer, [await saved(url, ++clock)])).status).toBe(400);
      expect((await push("/v1/sync/calendar-links", bearer, [link(uuid(), ++clock, { url })])).status).toBe(400);
    }
  });

  it("reports stale, not limit_reached, for a row that lost to a tombstone the same push then drops (task 233)", async () => {
    const { bearer, userId } = await account();
    const cap = SYNC_TABLES.calendarLinks.cap;
    const x = uuid();
    // X was deleted (the oldest tombstone).
    await push("/v1/sync/calendar-links", bearer, [tombstone(x, T0 + 100)]);
    // An older live X arrives with `cap` new deletions: X loses to its tombstone, which this push then drops (past the limit on kept tombstones).
    const others = Array.from({ length: cap }, () => uuid());
    const answer = await push("/v1/sync/calendar-links", bearer, [link(x, T0), ...others.map((id, i) => tombstone(id, T0 + 200 + i))]);
    expect(answer.status).toBe(200);
    expect(answer.body.results[0]).toEqual({ id: x, outcome: "stale", updatedAt: T0 + 100 });
    expect(answer.body.results.slice(1).every((result) => result.outcome === "applied")).toBe(true);
    const stored = await db().select().from(syncCalendarLinks).where(eq(syncCalendarLinks.userId, userId));
    expect(stored.map((row) => row.id)).not.toContain(x);
    // A push over the live limit still says limit_reached, from the same in-batch read.
    const live = Array.from({ length: cap + 1 }, () => uuid());
    const over = await push("/v1/sync/calendar-links", bearer, live.map((id) => link(id, T0 + 500)));
    expect(over.body.results.map((result) => result.outcome)).toEqual([...Array(cap).fill("applied"), "limit_reached"]);
  });

  it("cuts a pull page at its byte budget, keeps at least one row, and the cursor carries on (task 233)", async () => {
    const { bearer } = await account();
    // 208 list lines of 1000 CJK characters (3000 bytes each in JSON), 16 to a push to stay under 64 KB.
    const ids: string[] = [];
    for (let batch = 0; batch < 13; batch++) {
      const rows = Array.from({ length: 16 }, (_, i) => item(uuid(), T0 + batch * 16 + i, { title: "\u6f22".repeat(1000) }));
      ids.push(...rows.map((row) => row.id));
      expect((await push("/v1/sync/list-items", bearer, rows)).status).toBe(200);
    }
    const seen: string[] = [];
    let cursor = "0";
    let pages = 0;
    for (let guard = 0; guard < 10; guard++) {
      const page = await pull("/v1/sync/list-items", bearer, cursor, 200);
      pages += 1;
      const size = new TextEncoder().encode(JSON.stringify(page.body.rows)).length;
      expect(size).toBeLessThanOrEqual(MAX_PULL_PAGE_BYTES);
      expect(page.body.rows.length).toBeGreaterThan(0);
      seen.push(...page.body.rows.map((row) => String(row.id)));
      cursor = page.body.cursor;
      if (!page.body.more) break;
    }
    expect(pages).toBeGreaterThan(1);
    expect(seen).toEqual(ids);
    expect((await pull("/v1/sync/list-items", bearer, cursor)).body).toEqual({ rows: [], cursor, more: false, reset: false, resetReason: null, epoch: "0" });
  });

  it("rowsWithinBudget keeps whole rows up to the budget, and always the first", () => {
    const row = { title: "x".repeat(98) }; // 110 bytes of JSON; [row,row] is 223
    expect(rowsWithinBudget([row, row, row], 223)).toBe(2);
    expect(rowsWithinBudget([row, row, row], 222)).toBe(1);
    expect(JSON.stringify([row, row]).length).toBe(223);
    expect(rowsWithinBudget([row, row], 10)).toBe(1);
    expect(rowsWithinBudget([], 10)).toBe(0);
  });
});

// ───────────────────────── stable IDs ─────────────────────────

describe("stable IDs", () => {
  it("the starter IDs are the UUIDv5 values the comments say", async () => {
    expect(await uuidV5("python.org", "6ba7b810-9dad-11d1-80b4-00c04fd430c8")).toBe("886313e1-3b8a-5372-9b90-0c9aee199e5d");
    expect(SYNC_ID_NAMESPACE).toBe("30e52bf9-b327-4203-8d86-34699adc1d77");
    expect(await uuidV5("starter-list-item:do:Go outside")).toBe(STARTER_LIST_ITEM_IDS.goOutside);
    expect(await uuidV5("starter-list-item:get:Concert tickets")).toBe(STARTER_LIST_ITEM_IDS.concertTickets);
    expect(await uuidV5("https://news.ycombinator.com/")).toBe(STARTER_SITE_IDS.hackerNews);
    expect(await uuidV5("https://www.wired.com/category/science/")).toBe(STARTER_SITE_IDS.wiredScience);
    expect(await uuidV5("https://arstechnica.com/space/")).toBe(STARTER_SITE_IDS.arsTechnicaSpace);
  });

  it("two phones following one site or saving one article meet in one row", async () => {
    const { bearer } = await account();
    const phoneA = await site("https://news.ycombinator.com/", STARTER_UPDATED_AT, { title: "Hacker News", feedUrl: "https://news.ycombinator.com/rss" });
    const phoneB = await site("https://news.ycombinator.com/", T0, { title: "Hacker News", category: "Tech", feedUrl: "https://news.ycombinator.com/rss" });
    await push("/v1/sync/sites", bearer, [phoneA]);
    await push("/v1/sync/sites", bearer, [phoneB]);
    const sites = (await pull("/v1/sync/sites", bearer)).body.rows;
    expect(sites).toHaveLength(1);
    expect(sites[0]).toMatchObject({ id: STARTER_SITE_IDS.hackerNews, category: "Tech" });
    await push("/v1/sync/saved-items", bearer, [await saved("https://news.example.com/x", T0, { notes: "a" })]);
    await push("/v1/sync/saved-items", bearer, [await saved("https://news.example.com/x", T0 + 1, { notes: "b" })]);
    expect((await pull("/v1/sync/saved-items", bearer)).body.rows).toHaveLength(1);
  });

  it("accepts upper-case IDs and answers in lower case", async () => {
    const { bearer } = await account();
    const id = uuid().toUpperCase();
    expect((await push("/v1/sync/list-items", bearer, [item(id, T0)])).body.results).toEqual([{ id: id.toLowerCase(), outcome: "applied", updatedAt: T0 }]);
    const upperSite = await site("https://news.example.com/", T0);
    expect((await push("/v1/sync/sites", bearer, [{ ...upperSite, id: upperSite.id.toUpperCase() }])).status).toBe(200);
  });
});

// ───────────────────────── calendar links are credentials ─────────────────────────

describe("calendar links: encrypted at rest, never logged, never in an error", () => {
  it("stores only ciphertext bound to the account and row, and gives the link back to its owner", async () => {
    const logs = [vi.spyOn(console, "log"), vi.spyOn(console, "warn"), vi.spyOn(console, "error"), vi.spyOn(console, "info"), vi.spyOn(console, "debug")];
    const { bearer, userId } = await account();
    const id = uuid();
    await push("/v1/sync/calendar-links", bearer, [link(id, T0)]);
    const [row] = await db().select().from(syncCalendarLinks).where(eq(syncCalendarLinks.userId, userId));
    expect(row!.urlCiphertext).toMatch(/^v1\.[A-Za-z0-9+/]+=*$/);
    expect(row!.urlCiphertext).not.toContain("calendar.google.com");
    expect(JSON.stringify(row)).not.toContain("private-0123456789abcdef");
    // Two writes of the same link make different ciphertexts (a new IV each time).
    await push("/v1/sync/calendar-links", bearer, [link(id, T0 + 1)]);
    const [again] = await db().select().from(syncCalendarLinks).where(eq(syncCalendarLinks.userId, userId));
    expect(again!.urlCiphertext).not.toBe(row!.urlCiphertext);
    expect((await pull("/v1/sync/calendar-links", bearer)).body.rows[0]!.url).toBe(SECRET_LINK);
    // A ciphertext moved to another row does not decrypt: a fixed 503, no link anywhere.
    const otherId = uuid();
    await push("/v1/sync/calendar-links", bearer, [link(otherId, T0)]);
    await env.DB.prepare("UPDATE sync_calendar_links SET url_ciphertext = ?1 WHERE id = ?2").bind(again!.urlCiphertext, otherId).run();
    const moved = await pull("/v1/sync/calendar-links", bearer);
    expect(moved.status).toBe(503);
    const text = JSON.stringify(moved.body);
    expect(text).toBe(JSON.stringify({ error: "sync_unavailable", message: "Sync is not available right now. Try again later" }));
    for (const spy of logs) expect(spy.mock.calls.flat().map(String).join(" ")).not.toContain("private-0123456789abcdef");
  });

  it("answers 503 on the calendar-link routes without the key, or with a malformed or different key, and the other routes still work", async () => {
    vi.spyOn(console, "error").mockImplementation(() => {});
    const { bearer } = await account();
    const id = uuid();
    await push("/v1/sync/calendar-links", bearer, [link(id, T0)]);
    for (const bad of [undefined, "", "short", btoa("x".repeat(31)), btoa("x".repeat(33)), `${btoa("y".repeat(32))}!`]) {
      const envBindings = bindings({ SYNC_ENCRYPTION_KEY: bad });
      const written = await push("/v1/sync/calendar-links", bearer, [link(uuid(), T0)], envBindings);
      expect(written.status, String(bad)).toBe(503);
      expect(written.body).toEqual({ error: "sync_unavailable", message: "Sync is not available right now. Try again later" });
      expect((await pull("/v1/sync/calendar-links", bearer, "0", undefined, envBindings)).status).toBe(503);
      expect((await push("/v1/sync/list-items", bearer, [item(uuid(), T0)], envBindings)).status).toBe(200);
    }
    // Another (well-formed) key cannot read what the first wrote.
    const other = bindings({ SYNC_ENCRYPTION_KEY: btoa("z".repeat(32)) });
    expect((await pull("/v1/sync/calendar-links", bearer, "0", undefined, other)).status).toBe(503);
    // Only the one live link was written; the refused pushes stored nothing.
    expect((await pull("/v1/sync/calendar-links", bearer)).body.rows).toHaveLength(1);
  });

  it("never quotes a refused link back in a 400", async () => {
    const { bearer } = await account();
    const response = await call("POST", "/v1/sync/calendar-links", bearer, { rows: [link(uuid(), T0, { url: `${SECRET_LINK} with space` })] });
    expect(response.status).toBe(400);
    expect(await response.text()).not.toContain("private-0123456789abcdef");
  });
});

// ───────────────────────── settings ─────────────────────────

describe("settings: each key merged by its own time", () => {
  it("keeps two phones' changes to different settings, and the later change of one setting", async () => {
    const { bearer } = await account();
    const first = await call("POST", "/v1/sync/settings", bearer, { zip: { value: "10001", updatedAt: T0 }, hudHue: { value: 120, updatedAt: T0 } });
    expect(await first.json()).toEqual({ results: [{ key: "zip", outcome: "applied", updatedAt: T0 }, { key: "hudHue", outcome: "applied", updatedAt: T0 }] });
    // Another phone changed only the hue, later, and the zip earlier.
    const second = await call("POST", "/v1/sync/settings", bearer, { zip: { value: "90210", updatedAt: T0 - 1 }, hudHue: { value: 200, updatedAt: T0 + 1 } });
    expect(await second.json()).toEqual({ results: [{ key: "zip", outcome: "stale", updatedAt: T0 }, { key: "hudHue", outcome: "applied", updatedAt: T0 + 1 }] });
    await call("POST", "/v1/sync/settings", bearer, { hudLightness: { value: null, updatedAt: T0 } });
    const pulled = await call("GET", "/v1/sync/settings", bearer);
    expect(pulled.headers.get("cache-control")).toBe("no-store");
    expect(await pulled.json()).toEqual({
      zip: { value: "10001", updatedAt: T0 },
      hudHue: { value: 200, updatedAt: T0 + 1 },
      hudLightness: { value: null, updatedAt: T0 },
      epoch: "0",
    });
  });

  it("removing the zip is a null value with its own time", async () => {
    const { bearer } = await account();
    await call("POST", "/v1/sync/settings", bearer, { zip: { value: "10001", updatedAt: T0 } });
    await call("POST", "/v1/sync/settings", bearer, { zip: { value: null, updatedAt: T0 + 1 } });
    expect(await (await call("GET", "/v1/sync/settings", bearer)).json()).toEqual({ zip: { value: null, updatedAt: T0 + 1 }, epoch: "0" });
  });
});
