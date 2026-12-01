import { env } from "cloudflare:workers";
import { eq } from "drizzle-orm";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { app } from "../src/app.ts";
import {
  account as accountTable,
  entitlements,
  session,
  syncCalendarLinks,
  syncListItems,
  syncSavedItems,
  syncEpoch,
  syncSettings,
  syncSites,
  syncState,
  user,
  verification,
} from "../src/db/schema.ts";
/** The product IDs the deleted subscription code knew (task 256); old rows in the kept table may carry them. */
const SUBSCRIPTION_PRODUCT_ID = "technology.artisan.seasign.monthly";
const AI_SUBSCRIPTION_PRODUCT_ID = "technology.artisan.seasign.ai.monthly";
import { STARTER_UPDATED_AT } from "../src/lib/sync-ids.ts";
import { INTERESTS_MAX_UTF16 } from "../src/routes/sync.ts";
import { signInAs } from "./apple-sign-in.ts";
import { startWorker } from "./start-worker.ts";
import { BASE, DAY, MINUTE, account, bindings, call, db, insertRow, setUpWorld, stubOutbound } from "./sync-world.ts";

startWorker();
setUpWorld();

// The AI mode and the interests sync between a person's phones (task 244;
// the user's decision of 2026-11-30) as the settings `aiMode` and
// `aiInterests`: last writer wins per key, like the other settings; the
// interests are encrypted at rest and never logged. THE HARD RULE (since task
// 255: Seasign never pays for AI): syncing a mode of ai_search is data only;
// POST /v1/discover runs only on a key sent in that request.

const T0 = Date.UTC(2026, 10, 1, 12, 0, 0);
/** Words that must never reach a log line or a stored row in plain text. */
const INTERESTS = "tide pools, new telescopes, lake ice";
const SECRET_WORD = "telescopes";
const SYNC_UNAVAILABLE = { error: "sync_unavailable", message: "Sync is not available right now. Try again later" };
const INVALID_REQUEST = { error: "invalid_request", message: "The sync request is not in the expected form" };

let logged: () => string = () => "";

beforeEach(async () => {
  await db().delete(syncCalendarLinks);
  await db().delete(syncSites);
  await db().delete(syncSavedItems);
  await db().delete(syncListItems);
  await db().delete(syncSettings);
  await db().delete(syncState);
  await db().delete(syncEpoch);
  await db().delete(entitlements);
  await db().delete(verification);
  await db().delete(session);
  await db().delete(accountTable);
  await db().delete(user);
  const spies = (["log", "info", "warn", "error", "debug"] as const).map((method) => vi.spyOn(console, method).mockImplementation(() => {}));
  logged = () => spies.flatMap((spy) => spy.mock.calls.flat()).map(String).join("\n");
});

afterEach(() => {
  // Interests are never logged, whatever the test did.
  expect(logged()).not.toContain(SECRET_WORD);
  expect(logged()).not.toContain("tide pools");
  vi.restoreAllMocks();
});

const settings = (bearer: string, body: unknown, envBindings = bindings()) => call("POST", "/v1/sync/settings", bearer, body, envBindings);
/** GET /v1/sync/settings; a 200's `epoch` (task 241, "0" here: the runbook never ran) is checked and left out of `body`. */
const pullSettings = async (bearer: string, envBindings = bindings()) => {
  const response = await call("GET", "/v1/sync/settings", bearer, undefined, envBindings);
  const body = (await response.json()) as Record<string, unknown>;
  if (response.status === 200) {
    expect(body.epoch).toBe("0");
    delete body.epoch;
  }
  return { status: response.status, body };
};
const storedSettings = (userId: string) => db().select().from(syncSettings).where(eq(syncSettings.userId, userId));

/** Two phones of one account: two sign-ins with the same Apple ID, two sessions, one user; with `row`, an old entitlement row too (task 256: none is needed). */
async function twoPhones(row: Parameters<typeof insertRow>[1] | null = null) {
  const sub = `apple-sub-244-${crypto.randomUUID()}`;
  const a = await signInAs(sub);
  const b = await signInAs(sub);
  expect(b.userId).toBe(a.userId);
  expect(b.bearer).not.toBe(a.bearer);
  if (row) await insertRow(a.userId, row);
  return { a: a.bearer, b: b.bearer, userId: a.userId };
}

// ───────────────────────── round trip ─────────────────────────

describe("aiMode and aiInterests: two phones, last writer wins per key", () => {
  it("round-trips both keys from one phone to the other, each merged by its own time", async () => {
    const { a, b } = await twoPhones();
    const first = await settings(a, { aiMode: { value: "ai_search", updatedAt: T0 }, aiInterests: { value: INTERESTS, updatedAt: T0 } });
    expect(first.status).toBe(200);
    expect(await first.json()).toEqual({
      results: [
        { key: "aiMode", outcome: "applied", updatedAt: T0 },
        { key: "aiInterests", outcome: "applied", updatedAt: T0 },
      ],
    });
    expect(await pullSettings(b)).toEqual({ status: 200, body: { aiMode: { value: "ai_search", updatedAt: T0 }, aiInterests: { value: INTERESTS, updatedAt: T0 } } });

    // Phone B: newer interests, an older mode (and an equal time keeps what is stored).
    const second = await settings(b, { aiMode: { value: "my_list", updatedAt: T0 - 1 }, aiInterests: { value: "lake ice", updatedAt: T0 + 1 } });
    expect(await second.json()).toEqual({
      results: [
        { key: "aiMode", outcome: "stale", updatedAt: T0 },
        { key: "aiInterests", outcome: "applied", updatedAt: T0 + 1 },
      ],
    });
    expect(await (await settings(b, { aiMode: { value: "my_list", updatedAt: T0 } })).json()).toEqual({ results: [{ key: "aiMode", outcome: "stale", updatedAt: T0 }] });
    expect((await pullSettings(a)).body).toEqual({ aiMode: { value: "ai_search", updatedAt: T0 }, aiInterests: { value: "lake ice", updatedAt: T0 + 1 } });

    // Turning AI search off on phone B reaches phone A; empty interests are a value too.
    await settings(b, { aiMode: { value: "my_list", updatedAt: T0 + 2 }, aiInterests: { value: "", updatedAt: T0 + 2 } });
    expect((await pullSettings(a)).body).toEqual({ aiMode: { value: "my_list", updatedAt: T0 + 2 }, aiInterests: { value: "", updatedAt: T0 + 2 } });
  });

  it("keeps the text exactly as typed: line breaks, tab, joiners inside words, emoji sequences, a flag", async () => {
    const { a, b } = await twoPhones();
    const typed = "tide pools,\n  new telescopes\t, می‌خواهم, \u{1F469}‍\u{1F52C} science, \u{1F3F4}\u{E0067}\u{E0062}\u{E0073}\u{E0063}\u{E0074}\u{E007F} lochs, ";
    expect((await settings(a, { aiInterests: { value: typed, updatedAt: T0 } })).status).toBe(200);
    expect((await pullSettings(b)).body).toEqual({ aiInterests: { value: typed, updatedAt: T0 } });
  });

  it("syncs alongside the other settings and leaves them alone", async () => {
    const { a, b } = await twoPhones();
    await settings(a, { zip: { value: "10001", updatedAt: T0 }, aiInterests: { value: INTERESTS, updatedAt: T0 } });
    await settings(b, { aiMode: { value: "ai_search", updatedAt: T0 + 5 }, hudHue: { value: 200, updatedAt: T0 + 5 } });
    expect((await pullSettings(a)).body).toEqual({
      zip: { value: "10001", updatedAt: T0 },
      hudHue: { value: 200, updatedAt: T0 + 5 },
      aiMode: { value: "ai_search", updatedAt: T0 + 5 },
      aiInterests: { value: INTERESTS, updatedAt: T0 },
    });
  });

  it("holds a phone's time to the server's clock, as the other settings", async () => {
    const { a, b } = await twoPhones();
    const ahead = Date.now() + 365 * DAY;
    await settings(a, { aiMode: { value: "ai_search", updatedAt: ahead } });
    const pulled = (await pullSettings(b)).body.aiMode as { updatedAt: number };
    expect(pulled.updatedAt).toBeLessThanOrEqual(Date.now());
    // So a later real change from the other phone still wins.
    await settings(b, { aiMode: { value: "my_list", updatedAt: Date.now() + 1000 } });
    expect(((await pullSettings(a)).body.aiMode as { value: string }).value).toBe("my_list");
  });

  it("is the session account's own: another account sees nothing of it", async () => {
    const { a } = await twoPhones();
    const other = await account();
    await settings(a, { aiMode: { value: "ai_search", updatedAt: T0 }, aiInterests: { value: INTERESTS, updatedAt: T0 } });
    expect((await pullSettings(other.bearer)).body).toEqual({});
  });
});

// ───────────────────────── validation and caps ─────────────────────────

describe("aiMode and aiInterests: validation and caps", () => {
  it("refuses a value of the wrong shape, too long, or with a hidden character, with the fixed 400 that quotes nothing", async () => {
    const { a, userId } = await twoPhones();
    const entry = (value: unknown, updatedAt: number = T0) => ({ value, updatedAt });
    const bad: Record<string, unknown>[] = [
      { aiMode: entry(null) },
      { aiMode: entry("") },
      { aiMode: entry("AI_SEARCH") },
      { aiMode: entry("ai") },
      { aiMode: entry(true) },
      { aiMode: entry(1) },
      { aiMode: { value: "ai_search" } },
      { aiMode: { value: "ai_search", updatedAt: T0, extra: 1 } },
      { aiMode: entry("ai_search", STARTER_UPDATED_AT - 1) },
      { aiMode: entry("ai_search", 1.5) },
      { aiInterests: entry(null) },
      { aiInterests: entry(42) },
      { aiInterests: entry(["tide pools"]) },
      { aiInterests: entry("t".repeat(INTERESTS_MAX_UTF16 + 1)) },
      { aiInterests: entry("\u{1F52D}".repeat(INTERESTS_MAX_UTF16 / 2) + "t") },
      { aiInterests: entry(`${SECRET_WORD}​`) },
      { aiInterests: entry(`﻿${SECRET_WORD}`) },
      { aiInterests: entry(`${SECRET_WORD}­`) },
      { aiInterests: entry(`‮${SECRET_WORD}`) },
      { aiInterests: entry(`${SECRET_WORD}⁦`) },
      { aiInterests: entry(`${SECRET_WORD}\u0007`) },
      { aiInterests: entry(`${SECRET_WORD}\u0085`) },
      { aiInterests: entry(`${SECRET_WORD} `) },
      { aiInterests: entry(`${SECRET_WORD}\ud83d`) },
      { aiInterests: entry(`${SECRET_WORD} ‍`) },
      { aiInterests: entry(`‌${SECRET_WORD}`) },
      { aiInterests: entry(`${SECRET_WORD}\u{E0041}`) },
      // One bad key refuses the whole push: the good zip is not stored either.
      { zip: entry("10001"), aiInterests: entry(`${SECRET_WORD}​`) },
      { aiInterests: entry(SECRET_WORD), aiMode: entry("on") },
    ];
    for (const [index, body] of bad.entries()) {
      const response = await settings(a, body);
      const text = await response.text();
      // The case's index only: a sliced body could split a surrogate pair, which the test runner cannot carry.
      expect(response.status, `case ${index}`).toBe(400);
      expect(JSON.parse(text)).toEqual(INVALID_REQUEST);
      expect(text).not.toContain(SECRET_WORD);
    }
    expect(await storedSettings(userId)).toEqual([]);
  });

  it("takes the interests at the cap in UTF-16 units, astral characters counting two", async () => {
    const { a, b } = await twoPhones();
    const plain = "t".repeat(INTERESTS_MAX_UTF16);
    expect((await settings(a, { aiInterests: { value: plain, updatedAt: T0 } })).status).toBe(200);
    expect(((await pullSettings(b)).body.aiInterests as { value: string }).value).toBe(plain);
    const astral = "\u{1F52D}".repeat(INTERESTS_MAX_UTF16 / 2);
    expect(astral.length).toBe(INTERESTS_MAX_UTF16);
    expect((await settings(a, { aiInterests: { value: astral, updatedAt: T0 + 1 } })).status).toBe(200);
    expect(((await pullSettings(b)).body.aiInterests as { value: string }).value).toBe(astral);
  });

  it("leaves out a stored mode this build does not know", async () => {
    const { a, userId } = await twoPhones();
    await settings(a, { aiMode: { value: "ai_search", updatedAt: T0 } });
    await env.DB.prepare("UPDATE sync_settings SET value = ?1 WHERE user_id = ?2 AND key = 'aiMode'").bind(JSON.stringify("always"), userId).run();
    expect((await pullSettings(a)).body).toEqual({});
  });
});

// ───────────────────────── encrypted at rest ─────────────────────────

describe("aiInterests: encrypted at rest, never logged", () => {
  it("stores only ciphertext, bound to the account and the setting, with a new IV each write", async () => {
    const { a, userId } = await twoPhones();
    await settings(a, { aiMode: { value: "ai_search", updatedAt: T0 }, aiInterests: { value: INTERESTS, updatedAt: T0 } });
    const rows = await storedSettings(userId);
    const interests = rows.find((row) => row.key === "aiInterests")!;
    const ciphertext = JSON.parse(interests.value) as string;
    expect(ciphertext).toMatch(/^v1\.[A-Za-z0-9+/]+=*$/);
    expect(JSON.stringify(rows)).not.toContain(SECRET_WORD);
    expect(JSON.stringify(rows)).not.toContain("tide");
    // The mode is not secret and is stored as it is.
    expect(rows.find((row) => row.key === "aiMode")!.value).toBe(JSON.stringify("ai_search"));

    await settings(a, { aiInterests: { value: INTERESTS, updatedAt: T0 + 1 } });
    const again = JSON.parse((await storedSettings(userId)).find((row) => row.key === "aiInterests")!.value) as string;
    expect(again).not.toBe(ciphertext);

    // Moved to another account, or into another setting's row, it does not
    // decrypt: left out and named unreadable (task 241; was a 503), the
    // other settings still answered.
    const other = await account();
    await settings(other.bearer, { zip: { value: "10001", updatedAt: T0 }, aiInterests: { value: "something else", updatedAt: T0 } });
    await env.DB.prepare("UPDATE sync_settings SET value = ?1 WHERE user_id = ?2 AND key = 'aiInterests'").bind(JSON.stringify(again), other.userId).run();
    const moved = await pullSettings(other.bearer);
    expect(moved).toEqual({ status: 200, body: { zip: { value: "10001", updatedAt: T0 }, unreadable: ["aiInterests"] } });
    expect(JSON.stringify(moved.body)).not.toContain("v1.");
    // A damaged value, or plain text where ciphertext belongs, is the same.
    await env.DB.prepare("UPDATE sync_settings SET value = ?1 WHERE user_id = ?2 AND key = 'aiInterests'").bind(JSON.stringify(INTERESTS), other.userId).run();
    expect(await pullSettings(other.bearer)).toEqual({ status: 200, body: { zip: { value: "10001", updatedAt: T0 }, unreadable: ["aiInterests"] } });
    // The owner still reads its own.
    expect((await pullSettings(a)).body.aiInterests).toEqual({ value: INTERESTS, updatedAt: T0 + 1 });
  });

  it("without the key, or with another: a push carrying interests is 503; a pull leaves them out, names them unreadable and answers the other settings (task 241)", async () => {
    const { a, userId } = await twoPhones();
    for (const bad of [undefined, "", "short", btoa("x".repeat(31)), `${btoa("y".repeat(32))}!`]) {
      const envBindings = bindings({ SYNC_ENCRYPTION_KEY: bad });
      // Nothing stored yet: a pull works, and a push without interests works.
      expect((await pullSettings(a, envBindings)).status, String(bad)).toBe(200);
      expect((await settings(a, { zip: { value: "10001", updatedAt: T0 } }, envBindings)).status).toBe(200);
      const refused = await settings(a, { aiMode: { value: "ai_search", updatedAt: T0 }, aiInterests: { value: INTERESTS, updatedAt: T0 } }, envBindings);
      expect(refused.status).toBe(503);
      expect(await refused.json()).toEqual(SYNC_UNAVAILABLE);
      // Nothing of the refused push was stored, not even the mode.
      expect((await storedSettings(userId)).map((row) => row.key)).toEqual(["zip"]);
    }
    await settings(a, { aiMode: { value: "ai_search", updatedAt: T0 + 1 }, aiInterests: { value: INTERESTS, updatedAt: T0 } });
    // zip, hudHue, hudLightness and aiMode still sync; aiInterests is named, never its ciphertext.
    const expected = { status: 200, body: { zip: { value: "10001", updatedAt: T0 }, aiMode: { value: "ai_search", updatedAt: T0 + 1 }, unreadable: ["aiInterests"] } };
    for (const bad of [undefined, "short", btoa("z".repeat(32))]) {
      const pulled = await pullSettings(a, bindings({ SYNC_ENCRYPTION_KEY: bad }));
      expect(pulled, String(bad)).toEqual(expected);
      expect(JSON.stringify(pulled.body)).not.toContain("v1.");
    }
    // With the key back, the interests are answered again and nothing is flagged.
    expect((await pullSettings(a)).body).toEqual({ zip: { value: "10001", updatedAt: T0 }, aiMode: { value: "ai_search", updatedAt: T0 + 1 }, aiInterests: { value: INTERESTS, updatedAt: T0 } });
    // A push carrying interests is still refused without the key.
    expect((await settings(a, { aiInterests: { value: "lake ice", updatedAt: T0 + 5 } }, bindings({ SYNC_ENCRYPTION_KEY: undefined }))).status).toBe(503);
    // A push of other settings still works without the key.
    expect((await settings(a, { hudHue: { value: 10, updatedAt: T0 } }, bindings({ SYNC_ENCRYPTION_KEY: undefined }))).status).toBe(200);
  });
});

// ───────────────────────── account deletion ─────────────────────────

describe("aiMode and aiInterests go with the account", () => {
  it("DELETE /v1/account removes both, and leaves another account's alone", async () => {
    const one = await twoPhones();
    const two = await twoPhones();
    for (const who of [one, two]) {
      expect((await settings(who.a, { aiMode: { value: "ai_search", updatedAt: T0 }, aiInterests: { value: INTERESTS, updatedAt: T0 } })).status).toBe(200);
    }
    const world = stubOutbound();
    const deleted = await app.request(`${BASE}/v1/account`, { method: "DELETE", headers: { authorization: `Bearer ${one.a}` } }, bindings());
    expect(deleted.status).toBe(200);
    expect(world.problems).toEqual([]);
    expect(await storedSettings(one.userId)).toEqual([]);
    expect((await storedSettings(two.userId)).map((row) => row.key).sort()).toEqual(["aiInterests", "aiMode"]);
    // The other phone's session went with the account.
    expect((await call("GET", "/v1/sync/settings", one.b)).status).toBe(401);
  });

  it("the user row's delete cascades to them", async () => {
    const one = await twoPhones();
    const two = await twoPhones();
    for (const who of [one, two]) await settings(who.a, { aiMode: { value: "my_list", updatedAt: T0 }, aiInterests: { value: INTERESTS, updatedAt: T0 } });
    await db().delete(user).where(eq(user.id, one.userId));
    const left = await db().select().from(syncSettings);
    expect(left).toHaveLength(2);
    expect(left.every((row) => row.userId === two.userId)).toBe(true);
  });
});

// ───────────────────────── THE HARD RULE ─────────────────────────

describe("THE HARD RULE (Seasign never pays for AI): a synced mode of ai_search never makes the server call AI", () => {
  /** POST /v1/discover as a signed-in phone with the synced interests, and no X-LLM-Key: the server has no key of its own to use. */
  const discover = (bearer: string, provider = "anthropic") =>
    app.request(
      `${BASE}/v1/discover`,
      {
        method: "POST",
        headers: { "content-type": "application/json", authorization: `Bearer ${bearer}` },
        body: JSON.stringify({ provider, interests: ["tide pools", "new telescopes"] }),
      },
      bindings(),
    );
  const INVALID_DISCOVER = { error: "invalid_request", message: "Send an X-LLM-Key header and a JSON body with provider and 1 to 20 interests of 1 to 80 characters" };

  const accounts: [string, Parameters<typeof insertRow>[1] | null][] = [
    ["no entitlement row", null],
    ["an old row of the plan without AI", { productId: SUBSCRIPTION_PRODUCT_ID }],
    ["an old row of the AI plan", { productId: AI_SUBSCRIPTION_PRODUCT_ID }],
  ];
  it.each(accounts)("an account with %s, with synced mode ai_search and interests, sending no key, gets 400 and no outbound call", async (_name, row) => {
    const { a, b } = await twoPhones(row);
    // Sync takes the mode: it is only data.
    expect((await settings(a, { aiMode: { value: "ai_search", updatedAt: T0 }, aiInterests: { value: INTERESTS, updatedAt: T0 } })).status).toBe(200);
    expect(((await pullSettings(b)).body.aiMode as { value: string }).value).toBe("ai_search");
    const world = stubOutbound();
    for (const bearer of [a, b]) {
      for (const provider of ["anthropic", "openai"]) {
        const response = await discover(bearer, provider);
        expect(response.status).toBe(400);
        expect(await response.json()).toEqual(INVALID_DISCOVER);
      }
    }
    // Any request to Anthropic, OpenAI (or anywhere) would be recorded here.
    expect(world.problems).toEqual([]);
    expect(world.spy).not.toHaveBeenCalled();
  });

  const lapsed: [string, Parameters<typeof insertRow>[1]][] = [
    ["expired", { state: "expired", expiresAt: Date.now() - DAY }],
    ["in billing retry", { state: "billing_retry" }],
    ["in its grace period", { state: "grace_period" }],
    ["revoked", { state: "revoked", revokedAt: Date.now() - DAY }],
    ["refunded", { revokedAt: Date.now() - MINUTE }],
  ];
  it.each(lapsed)("an account that synced mode ai_search and is now %s, sending no key, gets 400 and no outbound call", async (_name, lapse) => {
    const { a, b, userId } = await twoPhones({ productId: AI_SUBSCRIPTION_PRODUCT_ID });
    expect((await settings(a, { aiMode: { value: "ai_search", updatedAt: T0 }, aiInterests: { value: INTERESTS, updatedAt: T0 } })).status).toBe(200);
    await db().update(entitlements).set(lapse!).where(eq(entitlements.userId, userId));
    const world = stubOutbound();
    for (const bearer of [a, b]) {
      const response = await discover(bearer);
      expect(response.status).toBe(400);
      expect(await response.json()).toEqual(INVALID_DISCOVER);
    }
    // Sync goes on (task 256: a session is all it needs); the stored mode and interests stay, untouched and still encrypted.
    expect((await call("GET", "/v1/sync/settings", b)).status).toBe(200);
    const stored = await storedSettings(userId);
    expect(stored.map((row) => row.key).sort()).toEqual(["aiInterests", "aiMode"]);
    expect(JSON.stringify(stored)).not.toContain(SECRET_WORD);
    expect(world.problems).toEqual([]);
    expect(world.spy).not.toHaveBeenCalled();
  });
});

