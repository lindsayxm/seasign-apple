// DELETE /v1/account (task 223). Real bearer sessions (test/apple-sign-in.ts),
// rows written straight into every table, Apple's Sign in with Apple
// endpoints and Google's channels.stop answered by a stubbed fetch that
// records each call, and a test-only Sign in with Apple key made here.
// Nothing is a real key and nothing leaves the test.
import { env } from "cloudflare:workers";
import { afterEach, beforeAll, beforeEach, describe, expect, it, vi } from "vitest";
import { app } from "../src/app.ts";
import { accountEmail } from "../src/auth.ts";
import { markId } from "../src/lib/ai-use-marks.ts";
import { utcDay } from "../src/lib/ai-searches.ts";
import { appleRevokeDeadline, APPLE_REVOKE_TIMEOUT_MS } from "../src/lib/apple-revoke.ts";
import { USER_TABLES } from "../src/routes/account.ts";
import { postSignIn, signInAs } from "./apple-sign-in.ts";
import { anthropicBody, modelJson } from "./discover-fixtures.ts";
import { BASE, BUNDLE_ID, bindings, discover, fakeExecutionContext, insertRow, nextTransactionId, resetLimiter, setUpWorld, stubOutbound, type AnthropicReply } from "./discover-world.ts";

setUpWorld();

const SIWA_KEY_ID = "SIWAKEY223";
const TEAM_ID = "TEAMID0223";
const CODE = "c0de223.0.abcd.NOT-A-REAL-APPLE-CODE";
const REFRESH = "r-refresh-token-223-NOT-REAL";
const ACCESS = "a-access-token-223-NOT-REAL";
const GOOGLE_TOKEN = "ya29.fake-google-token-223-NOT-REAL";
const DEVICE = "aa".repeat(32);
const OTHER_DEVICE = "bb".repeat(32);
const SECRET = env.BETTER_AUTH_SECRET as string;
const DAY = 86_400_000;

let siwaPem = "";
let siwaPublic: CryptoKey;
const bytesToBase64 = (bytes: ArrayBuffer | Uint8Array) => btoa(String.fromCharCode(...new Uint8Array(bytes)));
const base64url = (text: string) => bytesToBase64(new TextEncoder().encode(text)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
const fromBase64url = (text: string) => Uint8Array.from(atob(text.replace(/-/g, "+").replace(/_/g, "/")), (char) => char.charCodeAt(0));

beforeAll(async () => {
  const pair = (await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"])) as CryptoKeyPair;
  const pkcs8 = (await crypto.subtle.exportKey("pkcs8", pair.privateKey)) as ArrayBuffer;
  siwaPem = `-----BEGIN PRIVATE KEY-----\n${bytesToBase64(pkcs8).replace(/(.{64})/g, "$1\n")}\n-----END PRIVATE KEY-----\n`;
  siwaPublic = pair.publicKey;
});

beforeEach(() => resetLimiter());
afterEach(() => {
  vi.restoreAllMocks();
  appleRevokeDeadline.ms = APPLE_REVOKE_TIMEOUT_MS;
});

/** The test environment with the Sign in with Apple secrets (or without, `siwa: false`). */
const testEnv = (siwa = true, extra: Record<string, unknown> = {}) =>
  bindings(siwa ? { APPLE_SIGN_IN_KEY: siwaPem, APPLE_SIGN_IN_KEY_ID: SIWA_KEY_ID, APPLE_SIGN_IN_TEAM_ID: TEAM_ID, ...extra } : extra);

function deleteAccount(bearer: string | null, headers: Record<string, string> = {}, envBindings = testEnv(), ctx?: ExecutionContext) {
  return app.request(`${BASE}/v1/account`, { method: "DELETE", headers: { ...(bearer ? { authorization: `Bearer ${bearer}` } : {}), ...headers } }, envBindings, ctx);
}

const getSession = (bearer: string) => app.request(`${BASE}/api/auth/get-session`, { headers: { authorization: `Bearer ${bearer}` } }, testEnv());

/** Everything written to the console. */
function captureConsole() {
  const spies = (["log", "info", "warn", "error", "debug"] as const).map((method) => vi.spyOn(console, method).mockImplementation(() => {}));
  return { text: () => spies.flatMap((spy) => spy.mock.calls.flat()).map(String).join("\n") };
}

let subSerial = 0;
const nextSub = () => `001223.${(++subSerial).toString(16).padStart(8, "0")}.0223`;

// ───────────────────────── rows in every table ─────────────────────────

/** Writes one row for `userId` in each table keyed by user (sessions come from sign-in), and channels for `device`. */
async function populate(userId: string, device: string, otid = nextTransactionId()): Promise<string> {
  const db = env.DB;
  const now = Date.now();
  await insertRow(userId, { originalTransactionId: otid });
  await db.batch([
    db.prepare("UPDATE user SET apple_email = ?1 WHERE id = ?2").bind(`${userId.slice(0, 8)}@privaterelay.appleid.com`, userId),
    db.prepare("INSERT INTO ai_searches (user_id, day, state, result, created_at, updated_at, give_backs) VALUES (?1, ?2, 'done', ?3, ?4, ?4, 0)").bind(userId, utcDay(now), JSON.stringify({ items: [], searchedAt: new Date(now).toISOString() }), now),
    db.prepare("INSERT INTO sync_state (user_id, revision) VALUES (?1, 6)").bind(userId),
    db.prepare("INSERT INTO sync_settings (user_id, key, value, updated_at, changed_at) VALUES (?1, 'zip', '\"10001\"', ?2, ?2)").bind(userId, now),
    db.prepare("INSERT INTO sync_calendar_links (user_id, id, updated_at, revision, changed_at, name, url_ciphertext) VALUES (?1, ?2, ?3, 1, ?3, 'Work', 'v1.AAAA')").bind(userId, crypto.randomUUID(), now),
    db.prepare("INSERT INTO sync_sites (user_id, id, updated_at, revision, changed_at, url) VALUES (?1, ?2, ?3, 2, ?3, 'https://news.example.com/')").bind(userId, crypto.randomUUID(), now),
    db.prepare("INSERT INTO sync_saved_items (user_id, id, updated_at, revision, changed_at, link, notes) VALUES (?1, ?2, ?3, 3, ?3, 'https://news.example.com/a', 'my notes')").bind(userId, crypto.randomUUID(), now),
    db.prepare("INSERT INTO sync_list_items (user_id, id, updated_at, revision, changed_at, kind, title) VALUES (?1, ?2, ?3, 4, ?3, 'do', 'Go outside')").bind(userId, crypto.randomUUID(), now),
    db.prepare("INSERT INTO sync_listen_links (user_id, id, updated_at, revision, changed_at, kind, canonical, name) VALUES (?1, ?2, ?3, 5, ?3, 'podcast', 'https://feeds.example.com/show', 'A show')").bind(userId, crypto.randomUUID(), now),
    db
      .prepare("INSERT INTO calendar_channels (id, token_hash, resource_id, device_token, environment, expires_at, created_at) VALUES (?1, 'h', ?2, ?3, 'production', ?4, ?5)")
      .bind(crypto.randomUUID(), `res-${crypto.randomUUID()}`, device, now + 5 * DAY, now),
  ]);
  return otid;
}

/** Every table of the database (not SQLite's, D1's or the migrations' own) with whether it has a user_id column. */
async function tables(): Promise<{ name: string; hasUserId: boolean }[]> {
  const { results } = await env.DB.prepare(
    "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name NOT LIKE '_cf_%' AND name <> 'd1_migrations' ORDER BY name",
  ).all<{ name: string }>();
  const out: { name: string; hasUserId: boolean }[] = [];
  for (const { name } of results) {
    const columns = await env.DB.prepare("SELECT name FROM pragma_table_info(?1)").bind(name).all<{ name: string }>();
    out.push({ name, hasUserId: columns.results.some((column) => column.name === "user_id") });
  }
  return out;
}

/** How many rows of each table belong to `userId` (the user table by id; calendar_channels by the device). */
async function holdings(userId: string, device: string): Promise<Record<string, number>> {
  const counts: Record<string, number> = {};
  for (const { name, hasUserId } of await tables()) {
    let statement: D1PreparedStatement | null = null;
    if (hasUserId) statement = env.DB.prepare(`SELECT COUNT(*) AS n FROM ${name} WHERE user_id = ?1`).bind(userId);
    else if (name === "user") statement = env.DB.prepare("SELECT COUNT(*) AS n FROM user WHERE id = ?1").bind(userId);
    else if (name === "calendar_channels") statement = env.DB.prepare("SELECT COUNT(*) AS n FROM calendar_channels WHERE device_token = ?1").bind(device);
    if (statement) counts[name] = (await statement.first<{ n: number }>())!.n;
  }
  return counts;
}

// ───────────────────────── the stubbed outside world ─────────────────────────

type Call = { url: string; form: URLSearchParams; redirect: string | undefined; body: string };
type Reply = (call: Call, signal: AbortSignal | undefined) => Response | Promise<Response>;

function idToken(claims: Record<string, unknown>): string {
  return `${base64url(JSON.stringify({ kid: "apple", alg: "RS256" }))}.${base64url(JSON.stringify(claims))}.c2lnbmF0dXJl`;
}

const tokenAnswer = (sub: string, extra: Record<string, unknown> = {}) =>
  new Response(
    JSON.stringify({
      access_token: ACCESS,
      token_type: "Bearer",
      expires_in: 3600,
      refresh_token: REFRESH,
      id_token: idToken({ iss: "https://appleid.apple.com", aud: BUNDLE_ID, sub, iat: 1, exp: 2 }),
      ...extra,
    }),
    { status: 200, headers: { "content-type": "application/json" } },
  );

/** Replaces fetch: Apple's token and revoke endpoints and Google's channels.stop. Anything else is a problem. */
function stubWorld(options: { token?: Reply; revoke?: Reply; google?: Reply } = {}) {
  const calls: Call[] = [];
  const problems: string[] = [];
  vi.spyOn(globalThis, "fetch").mockImplementation(async (input, init) => {
    const request = new Request(input as RequestInfo, init);
    const body = new TextDecoder().decode(await request.arrayBuffer());
    const call = { url: request.url, form: new URLSearchParams(body), redirect: init?.redirect, body };
    calls.push(call);
    const reply =
      request.url === "https://appleid.apple.com/auth/token"
        ? options.token
        : request.url === "https://appleid.apple.com/auth/revoke"
          ? options.revoke
          : request.url === "https://www.googleapis.com/calendar/v3/channels/stop"
            ? options.google
            : undefined;
    if (!reply) {
      problems.push(`unexpected request to ${request.url}`);
      throw new Error("unexpected request");
    }
    return reply(call, init?.signal ?? undefined);
  });
  return { calls, problems };
}

/** Checks the client secret: ES256 with the test key, header and claims as Apple's page asks. */
async function checkClientSecret(secret: string): Promise<void> {
  const [header, payload, signature] = secret.split(".");
  expect(JSON.parse(new TextDecoder().decode(fromBase64url(header!)))).toEqual({ alg: "ES256", kid: SIWA_KEY_ID });
  const claims = JSON.parse(new TextDecoder().decode(fromBase64url(payload!))) as Record<string, number | string>;
  expect(claims).toEqual({ iss: TEAM_ID, iat: expect.any(Number), exp: expect.any(Number), aud: "https://appleid.apple.com", sub: BUNDLE_ID });
  expect(Number(claims.exp) - Number(claims.iat)).toBe(300);
  expect(Math.abs(Number(claims.iat) - Date.now() / 1000)).toBeLessThan(60);
  const ok = await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, siwaPublic, fromBase64url(signature!), new TextEncoder().encode(`${header}.${payload}`));
  expect(ok).toBe(true);
}

// ───────────────────────── tests ─────────────────────────

describe("DELETE /v1/account: what is deleted", () => {
  it("leaves no row of the person in any table, ends every session, and leaves another person's rows alone", async () => {
    const sub = nextSub();
    const first = await signInAs(sub);
    const second = await signInAs(sub); // a second phone: same user, another session
    expect(second.userId).toBe(first.userId);
    const other = await signInAs(nextSub());
    const otid = await populate(first.userId, DEVICE);
    await populate(other.userId, OTHER_DEVICE);

    const mine = await holdings(first.userId, DEVICE);
    expect(mine.session).toBe(2);
    for (const table of ["user", "account", "entitlements", "ai_searches", "calendar_channels", ...USER_TABLES]) expect(mine[table], table).toBeGreaterThan(0);
    const theirsBefore = await holdings(other.userId, OTHER_DEVICE);
    const marksBefore = (await env.DB.prepare("SELECT COUNT(*) AS n FROM ai_search_marks").first<{ n: number }>())!.n;

    const world = stubWorld();
    const logs = captureConsole();
    const response = await deleteAccount(first.bearer, { "x-device-token": DEVICE });
    expect(response.status).toBe(200);
    expect(response.headers.get("cache-control")).toBe("no-store");
    expect(await response.json()).toEqual({ deleted: true, appleAccessRevoked: false, subscriptionMayRenew: true });
    expect(world.calls).toEqual([]);

    // Every table, found from the database itself, so a table added later without a rule fails here.
    // sync_epoch (task 241) is one database-wide value with no user data.
    const known = new Set(["user", "calendar_channels", "verification", "ai_search_marks", "sync_epoch", ...USER_TABLES]);
    for (const { name, hasUserId } of await tables()) expect(known.has(name) || hasUserId, `table ${name} has no deletion rule in task 223`).toBe(true);
    const after = await holdings(first.userId, DEVICE);
    for (const [table, count] of Object.entries(after)) expect(count, table).toBe(0);
    expect(await env.DB.prepare("SELECT COUNT(*) AS n FROM user WHERE email = ?1").bind(accountEmail(sub)).first<{ n: number }>()).toEqual({ n: 0 });
    expect(await env.DB.prepare("SELECT COUNT(*) AS n FROM account WHERE account_id = ?1").bind(sub).first<{ n: number }>()).toEqual({ n: 0 });
    expect(await holdings(other.userId, OTHER_DEVICE)).toEqual(theirsBefore);

    // The only thing written: one mark (one subscription, today's row), naming nobody.
    const marks = await env.DB.prepare("SELECT id, expires_at AS expiresAt FROM ai_search_marks").all<{ id: string; expiresAt: number }>();
    expect(marks.results).toHaveLength(marksBefore + 1);
    const today = utcDay(Date.now());
    const expected = await markId(SECRET, otid, today);
    const mark = marks.results.find((row) => row.id === expected);
    for (const row of marks.results) {
      expect(row.id).toMatch(/^[0-9a-f]{64}$/);
      expect(row.id).not.toContain(otid);
      expect(row.id).not.toContain(first.userId);
    }
    expect(mark?.expiresAt).toBe(Date.parse(`${today}T00:00:00Z`) + 2 * DAY);

    // Both sessions stop at once: the bearer that deleted and the other phone's.
    for (const bearer of [first.bearer, second.bearer]) {
      expect((await deleteAccount(bearer)).status).toBe(401);
      const session = await getSession(bearer);
      expect(await session.json()).toBeNull();
    }
    // The other person is still signed in.
    expect(((await (await getSession(other.bearer)).json()) as { user: { id: string } }).user.id).toBe(other.userId);
    expect(logs.text()).not.toContain(first.userId);
  });

  it("needs no subscription: an account with none, and one with only a lapsed one, are deleted", async () => {
    stubWorld();
    const none = await signInAs(nextSub());
    const response = await deleteAccount(none.bearer);
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ deleted: true, appleAccessRevoked: false, subscriptionMayRenew: false });
    expect((await holdings(none.userId, DEVICE)).user).toBe(0);

    const lapsed = await signInAs(nextSub());
    await insertRow(lapsed.userId, { state: "expired", expiresAt: Date.now() - DAY });
    await insertRow(lapsed.userId, { state: "revoked", revokedAt: Date.now() - DAY });
    const second = await deleteAccount(lapsed.bearer);
    expect(second.status).toBe(200);
    expect(await second.json()).toEqual({ deleted: true, appleAccessRevoked: false, subscriptionMayRenew: false });
    const left = await holdings(lapsed.userId, DEVICE);
    expect(left.user).toBe(0);
    expect(left.entitlements).toBe(0);
  });

  it("says the subscription may renew for a grace-period or billing-retry row", async () => {
    stubWorld();
    for (const state of ["grace_period", "billing_retry"]) {
      const person = await signInAs(nextSub());
      await insertRow(person.userId, { state });
      const response = await deleteAccount(person.bearer);
      expect(await response.json()).toEqual({ deleted: true, appleAccessRevoked: false, subscriptionMayRenew: true });
    }
  });

  it("refuses without a session (401), and the user ID never comes from the request", async () => {
    stubWorld();
    const person = await signInAs(nextSub());
    const victim = await signInAs(nextSub());
    expect((await deleteAccount(null)).status).toBe(401);
    expect((await deleteAccount("not-a-token")).status).toBe(401);
    // Headers and a query naming another user change nothing: the session's user is deleted.
    const response = await app.request(
      `${BASE}/v1/account?userId=${victim.userId}`,
      { method: "DELETE", headers: { authorization: `Bearer ${person.bearer}`, "x-user-id": victim.userId } },
      testEnv(),
    );
    expect(response.status).toBe(200);
    expect((await holdings(person.userId, DEVICE)).user).toBe(0);
    expect((await holdings(victim.userId, DEVICE)).user).toBe(1);
  });

  it("answers 503 without the auth secret, before anything is read", async () => {
    const person = await signInAs(nextSub());
    const response = await deleteAccount(person.bearer, {}, testEnv(true, { BETTER_AUTH_SECRET: undefined }));
    expect(response.status).toBe(503);
    expect(((await response.json()) as { error: string }).error).toBe("auth_unavailable");
    expect((await holdings(person.userId, DEVICE)).user).toBe(1);
  });
});

describe("DELETE /v1/account: body, cache and refusals", () => {
  it("refuses a body over the 64 KB cap with the fixed 400 before anything is read, and ignores a small body", async () => {
    const person = await signInAs(nextSub());
    const world = stubWorld();
    const big = await app.request(
      `${BASE}/v1/account`,
      { method: "DELETE", headers: { authorization: `Bearer ${person.bearer}`, "content-type": "application/json", "x-apple-authorization-code": CODE }, body: "x".repeat(64 * 1024 + 1) },
      testEnv(),
    );
    expect(big.status).toBe(400);
    expect(big.headers.get("cache-control")).toBe("no-store");
    expect(await big.json()).toEqual({ error: "invalid_request", message: "The request body is too large" });
    expect((await holdings(person.userId, DEVICE)).user).toBe(1);
    expect(world.calls).toEqual([]);

    const small = await app.request(
      `${BASE}/v1/account`,
      { method: "DELETE", headers: { authorization: `Bearer ${person.bearer}`, "content-type": "application/json" }, body: JSON.stringify({ userId: "someone-else" }) },
      testEnv(),
    );
    expect(small.status).toBe(200);
    expect((await holdings(person.userId, DEVICE)).user).toBe(0);
  });

  it("says no-store on its refusals too", async () => {
    stubWorld();
    captureConsole();
    const unauthorized = await deleteAccount(null);
    expect(unauthorized.status).toBe(401);
    expect(unauthorized.headers.get("cache-control")).toBe("no-store");
    expect(await unauthorized.json()).toEqual({ error: "unauthorized", message: "Sign in again" });

    const person = await signInAs(nextSub());
    const real = env.DB;
    const broken = new Proxy(real, {
      get(target, property) {
        if (property === "batch") return () => Promise.reject(new Error("D1 down (test)"));
        const value = Reflect.get(target, property, target);
        return typeof value === "function" ? value.bind(target) : value;
      },
    });
    const unavailable = await deleteAccount(person.bearer, {}, testEnv(true, { DB: broken }));
    expect(unavailable.status).toBe(503);
    expect(unavailable.headers.get("cache-control")).toBe("no-store");
    expect(((await unavailable.json()) as { error: string }).error).toBe("deletion_unavailable");
    expect((await holdings(person.userId, DEVICE)).user).toBe(1);
  });
});

describe("DELETE /v1/account: a failure in the middle", () => {
  it("rolls everything back when the user row's delete fails after earlier statements ran, and a retry then works", async () => {
    const sub = nextSub();
    const first = await signInAs(sub);
    const second = await signInAs(sub);
    await populate(first.userId, DEVICE);
    const before = await holdings(first.userId, DEVICE);
    const marksBefore = (await env.DB.prepare("SELECT id FROM ai_search_marks ORDER BY id").all()).results;
    stubWorld();
    const logs = captureConsole();

    // A real SQL failure inside the batch: the marks and the channel delete have run when the user delete aborts.
    await env.DB.prepare("CREATE TRIGGER t223_abort_user_delete BEFORE DELETE ON user BEGIN SELECT RAISE(ABORT, 'test abort 223'); END").run();
    let response: Response;
    try {
      response = await deleteAccount(first.bearer, { "x-device-token": DEVICE });
    } finally {
      await env.DB.prepare("DROP TRIGGER t223_abort_user_delete").run();
    }
    expect(response.status).toBe(503);
    // Task 234: the text is true whether the batch failed or only its answer was lost.
    expect(await response.json()).toEqual({ error: "deletion_unavailable", message: "We could not confirm that your account was deleted. Try again; if you are then asked to sign in, it was deleted" });
    expect(await holdings(first.userId, DEVICE)).toEqual(before);
    expect((await env.DB.prepare("SELECT id FROM ai_search_marks ORDER BY id").all()).results).toEqual(marksBefore);
    // Both sessions still work.
    for (const bearer of [first.bearer, second.bearer]) expect(((await (await getSession(bearer)).json()) as { user: { id: string } }).user.id).toBe(first.userId);
    expect(logs.text()).toContain("account-delete: database failed; deletion not confirmed");
    expect(logs.text()).not.toContain("test abort 223");

    const retry = await deleteAccount(second.bearer, { "x-device-token": DEVICE });
    expect(retry.status).toBe(200);
    for (const [table, count] of Object.entries(await holdings(first.userId, DEVICE))) expect(count, table).toBe(0);
  });

  it("rolls back when the LAST statement fails, after the user row was already deleted inside the batch", async () => {
    const person = await signInAs(nextSub());
    await populate(person.userId, DEVICE);
    const before = await holdings(person.userId, DEVICE);
    stubWorld();
    captureConsole();
    // The last backstop statement is replaced by one that fails at run time (a NOT NULL constraint).
    const last = `DELETE FROM ${USER_TABLES[USER_TABLES.length - 1]} WHERE user_id = ?1`;
    const real = env.DB;
    const db = new Proxy(real, {
      get(target, property) {
        if (property === "prepare") return (query: string) => target.prepare(query === last ? "INSERT INTO ai_search_marks (id, expires_at) VALUES (?1, NULL)" : query);
        const value = Reflect.get(target, property, target);
        return typeof value === "function" ? value.bind(target) : value;
      },
    });
    const response = await deleteAccount(person.bearer, { "x-device-token": DEVICE }, testEnv(true, { DB: db }));
    expect(response.status).toBe(503);
    // The user row and its account row came back together: never a user without its account.
    expect(await holdings(person.userId, DEVICE)).toEqual(before);
    expect(((await (await getSession(person.bearer)).json()) as { user: { id: string } }).user.id).toBe(person.userId);
  });
});

describe("DELETE /v1/account: the batch commits but its answer is lost (task 234)", () => {
  it("answers the 503 whose text stays true, and the retry's 401 shows the account is gone", async () => {
    const person = await signInAs(nextSub());
    await populate(person.userId, DEVICE);
    stubWorld();
    captureConsole();
    const real = env.DB;
    let batches = 0;
    const db = new Proxy(real, {
      get(target, property) {
        // The second batch is the deletion: it runs for real, then its answer is lost.
        if (property === "batch")
          return async (statements: D1PreparedStatement[]) => {
            const results = await target.batch(statements);
            if (++batches === 2) throw new Error("connection lost (test)");
            return results;
          };
        const value = Reflect.get(target, property, target);
        return typeof value === "function" ? value.bind(target) : value;
      },
    });
    const response = await deleteAccount(person.bearer, {}, testEnv(true, { DB: db }));
    expect(response.status).toBe(503);
    const { message } = (await response.json()) as { message: string };
    expect(message).not.toMatch(/nothing was deleted/i);
    const left = await holdings(person.userId, DEVICE);
    for (const table of ["user", ...USER_TABLES]) expect(left[table], table).toBe(0);
    expect((await deleteAccount(person.bearer)).status).toBe(401);
  });
});

describe("DELETE /v1/account: a replayed identity token", () => {
  it("cannot make the account again after the deletion (task 226's mark is kept)", async () => {
    const sub = nextSub();
    const person = await signInAs(sub);
    stubWorld();
    expect((await deleteAccount(person.bearer)).status).toBe(200);
    vi.restoreAllMocks();
    const replay = await postSignIn(person.token);
    expect(replay.status).toBe(401);
    expect(await replay.json()).toEqual({ error: "token_used", message: "This sign-in was already used; sign in with Apple again" });
    expect(await env.DB.prepare("SELECT COUNT(*) AS n FROM user WHERE email = ?1").bind(accountEmail(sub)).first<{ n: number }>()).toEqual({ n: 0 });
    expect(await env.DB.prepare("SELECT COUNT(*) AS n FROM account WHERE account_id = ?1").bind(sub).first<{ n: number }>()).toEqual({ n: 0 });
    // A new sign-in (a fresh token) is a new, empty account.
    const again = await signInAs(sub);
    expect(again.userId).not.toBe(person.userId);
  });
});

describe("DELETE /v1/account: revoking Sign in with Apple", () => {
  it("exchanges the code and revokes the refresh token, after the rows are gone", async () => {
    const sub = nextSub();
    const person = await signInAs(sub);
    let userRowsAtExchange = -1;
    const world = stubWorld({
      token: async () => {
        userRowsAtExchange = (await env.DB.prepare("SELECT COUNT(*) AS n FROM user WHERE id = ?1").bind(person.userId).first<{ n: number }>())!.n;
        return tokenAnswer(sub);
      },
      revoke: () => new Response(null, { status: 200 }),
    });
    const logs = captureConsole();
    const { ctx, waited } = fakeExecutionContext();
    const response = await deleteAccount(person.bearer, { "x-apple-authorization-code": CODE }, testEnv(), ctx);
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ deleted: true, appleAccessRevoked: true, subscriptionMayRenew: false });
    expect(waited).toHaveLength(1);
    expect(userRowsAtExchange).toBe(0);

    expect(world.calls.map((call) => call.url)).toEqual(["https://appleid.apple.com/auth/token", "https://appleid.apple.com/auth/revoke"]);
    const [exchange, revoke] = world.calls;
    expect([...exchange!.form.keys()].sort()).toEqual(["client_id", "client_secret", "code", "grant_type"]);
    expect(exchange!.form.get("client_id")).toBe(BUNDLE_ID);
    expect(exchange!.form.get("grant_type")).toBe("authorization_code");
    expect(exchange!.form.get("code")).toBe(CODE);
    await checkClientSecret(exchange!.form.get("client_secret")!);
    expect([...revoke!.form.keys()].sort()).toEqual(["client_id", "client_secret", "token", "token_type_hint"]);
    expect(revoke!.form.get("token")).toBe(REFRESH);
    expect(revoke!.form.get("token_type_hint")).toBe("refresh_token");
    expect(revoke!.form.get("client_id")).toBe(BUNDLE_ID);
    await checkClientSecret(revoke!.form.get("client_secret")!);
    for (const call of world.calls) expect(call.redirect).toBe("manual");

    const text = logs.text();
    for (const secret of [CODE, REFRESH, ACCESS, siwaPem.slice(40, 80), exchange!.form.get("client_secret")!, sub]) expect(text).not.toContain(secret);
  });

  it("revokes the access token when Apple gives no refresh token", async () => {
    const sub = nextSub();
    const person = await signInAs(sub);
    const world = stubWorld({ token: () => tokenAnswer(sub, { refresh_token: undefined }), revoke: () => new Response(null, { status: 200 }) });
    const response = await deleteAccount(person.bearer, { "x-apple-authorization-code": CODE });
    expect(((await response.json()) as { appleAccessRevoked: boolean }).appleAccessRevoked).toBe(true);
    expect(world.calls[1]!.form.get("token")).toBe(ACCESS);
    expect(world.calls[1]!.form.get("token_type_hint")).toBe("access_token");
  });

  it("does not revoke when Apple's answer names another Apple account or another app", async () => {
    for (const claims of [{ sub: "000999.someone-else.0001" }, { aud: "com.example.other" }, { iss: "https://evil.example" }, { id_token: "not-a-jwt" }]) {
      const sub = nextSub();
      const person = await signInAs(sub);
      const answer = "id_token" in claims ? tokenAnswer(sub, claims) : tokenAnswer(sub, { id_token: idToken({ iss: "https://appleid.apple.com", aud: BUNDLE_ID, sub, ...claims }) });
      const world = stubWorld({ token: () => answer, revoke: () => new Response(null, { status: 200 }) });
      captureConsole();
      const response = await deleteAccount(person.bearer, { "x-apple-authorization-code": CODE });
      expect(response.status).toBe(200);
      expect(await response.json()).toEqual({ deleted: true, appleAccessRevoked: false, subscriptionMayRenew: false });
      expect(world.calls.map((call) => call.url)).toEqual(["https://appleid.apple.com/auth/token"]);
      expect((await holdings(person.userId, DEVICE)).user).toBe(0);
      vi.restoreAllMocks();
    }
  });

  it("still deletes, and says not revoked, when there is no code, no secrets, or a code of the wrong shape", async () => {
    const cases: { headers: Record<string, string>; siwa: boolean }[] = [
      { headers: {}, siwa: true },
      { headers: { "x-apple-authorization-code": CODE }, siwa: false },
      { headers: { "x-apple-authorization-code": "x".repeat(1025) }, siwa: true },
      { headers: { "x-apple-authorization-code": "has space" }, siwa: true },
    ];
    for (const { headers, siwa } of cases) {
      const person = await signInAs(nextSub());
      const world = stubWorld();
      const logs = captureConsole();
      const response = await deleteAccount(person.bearer, headers, testEnv(siwa));
      expect(response.status).toBe(200);
      expect(await response.json()).toEqual({ deleted: true, appleAccessRevoked: false, subscriptionMayRenew: false });
      expect(world.calls).toEqual([]);
      expect((await holdings(person.userId, DEVICE)).user).toBe(0);
      expect(logs.text()).not.toContain(CODE);
      vi.restoreAllMocks();
    }
  });

  it("still deletes when the key is not a usable key", async () => {
    const person = await signInAs(nextSub());
    const world = stubWorld();
    captureConsole();
    const response = await deleteAccount(person.bearer, { "x-apple-authorization-code": CODE }, testEnv(true, { APPLE_SIGN_IN_KEY: "-----BEGIN PRIVATE KEY-----\nAAAA\n-----END PRIVATE KEY-----" }));
    expect(response.status).toBe(200);
    expect(((await response.json()) as { appleAccessRevoked: boolean }).appleAccessRevoked).toBe(false);
    expect(world.calls).toEqual([]);
  });

  it("still deletes when Apple refuses, fails, redirects, or does not answer in time; logs only fixed words", async () => {
    const replies: { token: (sub: string) => Reply; revoke?: Reply; line: string }[] = [
      { token: () => () => new Response(JSON.stringify({ error: "invalid_grant" }), { status: 400 }), line: "account-delete: apple token refused: status 400 invalid_grant" },
      { token: () => () => new Response(JSON.stringify({ error: `leak ${CODE}` }), { status: 400 }), line: "account-delete: apple token refused: status 400" },
      { token: () => () => new Response("oops", { status: 503 }), line: "account-delete: apple token refused: status 503" },
      { token: () => () => new Response(null, { status: 302, headers: { location: "https://evil.example/steal" } }), line: "account-delete: apple token refused: status 302" },
      { token: () => () => new Response("x".repeat(70 * 1024), { status: 200 }), line: "account-delete: apple token refused: status 200" },
      { token: () => () => new Response("not json", { status: 200 }), line: "account-delete: apple token answer unreadable" },
      { token: () => () => Promise.reject(new TypeError("network down")), line: "account-delete: apple unreachable" },
      {
        token: () => (_call, signal) => new Promise((_, reject) => signal?.addEventListener("abort", () => reject(new DOMException("aborted", "AbortError")))),
        line: "account-delete: apple timed out",
      },
      { token: (sub) => () => tokenAnswer(sub), revoke: () => new Response(JSON.stringify({ error: "invalid_client" }), { status: 400 }), line: "account-delete: apple revoke refused: status 400 invalid_client" },
    ];
    appleRevokeDeadline.ms = 50;
    for (const { token, revoke, line } of replies) {
      const sub = nextSub();
      const person = await signInAs(sub);
      const world = stubWorld({ token: token(sub), revoke });
      const logs = captureConsole();
      const response = await deleteAccount(person.bearer, { "x-apple-authorization-code": CODE });
      expect(response.status).toBe(200);
      expect(await response.json()).toEqual({ deleted: true, appleAccessRevoked: false, subscriptionMayRenew: false });
      expect((await holdings(person.userId, DEVICE)).user).toBe(0);
      expect(world.problems).toEqual([]);
      expect(world.calls.every((call) => call.url.startsWith("https://appleid.apple.com/"))).toBe(true);
      expect(logs.text()).toContain(line);
      for (const secret of [CODE, REFRESH, ACCESS, sub]) expect(logs.text()).not.toContain(secret);
      vi.restoreAllMocks();
    }
  });
});

describe("DELETE /v1/account: Apple's answer body never ends (task 234)", () => {
  /** A 200-or-other answer whose body sends a first piece and then nothing, ever; `cancelled` says whether the reader gave up on it. */
  function endlessAnswer(status: number) {
    const state = { cancelled: false };
    const body = new ReadableStream<Uint8Array>({
      start(controller) {
        controller.enqueue(new TextEncoder().encode('{"access_token":"'));
      },
      cancel() {
        state.cancelled = true;
      },
    });
    return { state, response: new Response(body, { status, headers: { "content-type": "application/json" } }) };
  }

  /** The request, or a failure after `ms` if it has not answered by then (without the fix it never answers). */
  /** Long enough for a loaded machine, far shorter than "never". */
  const ANSWER_BOUND_MS = 20_000;
  const TEST_TIMEOUT_MS = 30_000;

  async function answersWithin(request: Promise<Response> | Response, ms = ANSWER_BOUND_MS): Promise<Response> {
    let timer: ReturnType<typeof setTimeout> | undefined;
    const late = new Promise<never>((_, reject) => {
      timer = setTimeout(() => reject(new Error(`DELETE /v1/account did not answer within ${ms} ms`)), ms);
    });
    try {
      return await Promise.race([request, late]);
    } finally {
      clearTimeout(timer);
    }
  }

  it("answers within the deadline when the token answer's body never ends, says not revoked, and cancels the body", async () => {
    appleRevokeDeadline.ms = 50;
    const sub = nextSub();
    const person = await signInAs(sub);
    const endless = endlessAnswer(200);
    const world = stubWorld({ token: () => endless.response, revoke: () => new Response(null, { status: 200 }) });
    const logs = captureConsole();
    const response = await answersWithin(deleteAccount(person.bearer, { "x-apple-authorization-code": CODE }));
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ deleted: true, appleAccessRevoked: false, subscriptionMayRenew: false });
    expect(world.calls.map((call) => call.url)).toEqual(["https://appleid.apple.com/auth/token"]);
    expect(endless.state.cancelled).toBe(true);
    expect(logs.text()).toContain("account-delete: apple timed out");
    expect((await holdings(person.userId, DEVICE)).user).toBe(0);
  }, TEST_TIMEOUT_MS);

  it("answers within the deadline when a refused revocation's body never ends", async () => {
    // Long enough for the token step to finish under load, so the revoke call is made.
    appleRevokeDeadline.ms = 500;
    const sub = nextSub();
    const person = await signInAs(sub);
    const endless = endlessAnswer(400);
    stubWorld({ token: () => tokenAnswer(sub), revoke: () => endless.response });
    const logs = captureConsole();
    const response = await answersWithin(deleteAccount(person.bearer, { "x-apple-authorization-code": CODE }));
    expect(response.status).toBe(200);
    expect(((await response.json()) as { appleAccessRevoked: boolean }).appleAccessRevoked).toBe(false);
    expect(endless.state.cancelled).toBe(true);
    expect(logs.text()).toContain("account-delete: apple timed out");
  }, TEST_TIMEOUT_MS);

  it("counts Apple's 200 to the revocation as revoked without waiting for its body", async () => {
    // The default 8 s deadline: the answer must not wait for the body at all.
    const sub = nextSub();
    const person = await signInAs(sub);
    const endless = endlessAnswer(200);
    stubWorld({ token: () => tokenAnswer(sub), revoke: () => endless.response });
    const response = await answersWithin(deleteAccount(person.bearer, { "x-apple-authorization-code": CODE }));
    expect(response.status).toBe(200);
    expect(((await response.json()) as { appleAccessRevoked: boolean }).appleAccessRevoked).toBe(true);
    expect(endless.state.cancelled).toBe(true);
  }, TEST_TIMEOUT_MS);
});

describe("DELETE /v1/account: Google watch channels", () => {
  it("deletes this phone's channels and stops them at Google with the phone's token; other phones' stay", async () => {
    const person = await signInAs(nextSub());
    const now = Date.now();
    const device = "cc".repeat(32);
    const otherDevice = "dd".repeat(32);
    for (const [id, token] of [
      ["11111111-1111-4111-8111-111111111223", device],
      ["22222222-2222-4222-8222-222222222223", device],
      ["33333333-3333-4333-8333-333333333223", otherDevice],
    ] as const) {
      await env.DB.prepare("INSERT INTO calendar_channels (id, token_hash, resource_id, device_token, environment, expires_at, created_at) VALUES (?1, 'h', ?2, ?3, 'production', ?4, ?4)")
        .bind(id, `res-${id.slice(0, 4)}`, token, now + DAY)
        .run();
    }
    const world = stubWorld({ google: () => new Response("{}", { status: 200 }) });
    const logs = captureConsole();
    const response = await deleteAccount(person.bearer, { "x-device-token": device.toUpperCase(), "x-google-token": GOOGLE_TOKEN });
    expect(response.status).toBe(200);
    expect(world.calls.map((call) => JSON.parse(call.body) as unknown).sort((a, b) => JSON.stringify(a).localeCompare(JSON.stringify(b)))).toEqual([
      { id: "11111111-1111-4111-8111-111111111223", resourceId: "res-1111" },
      { id: "22222222-2222-4222-8222-222222222223", resourceId: "res-2222" },
    ]);
    expect(await env.DB.prepare("SELECT COUNT(*) AS n FROM calendar_channels WHERE device_token = ?1").bind(device).first()).toEqual({ n: 0 });
    expect(await env.DB.prepare("SELECT COUNT(*) AS n FROM calendar_channels WHERE device_token = ?1").bind(otherDevice).first()).toEqual({ n: 1 });
    expect(logs.text()).not.toContain(GOOGLE_TOKEN);
    expect(logs.text()).not.toContain(device);
  });

  it("deletes the channels without calling Google when no Google token is sent, and ignores a malformed device token", async () => {
    const person = await signInAs(nextSub());
    const device = "ee".repeat(32);
    await env.DB.prepare("INSERT INTO calendar_channels (id, token_hash, resource_id, device_token, environment, expires_at, created_at) VALUES (?1, 'h', 'r', ?2, 'production', ?3, ?3)")
      .bind("44444444-4444-4444-8444-444444444223", device, Date.now() + DAY)
      .run();
    const world = stubWorld();
    const bad = await signInAs(nextSub());
    // A malformed device token deletes nothing and refuses nothing.
    expect((await deleteAccount(bad.bearer, { "x-device-token": "zz-not-hex", "x-google-token": "short" })).status).toBe(200);
    expect(await env.DB.prepare("SELECT COUNT(*) AS n FROM calendar_channels WHERE device_token = ?1").bind(device).first()).toEqual({ n: 1 });
    expect((await deleteAccount(person.bearer, { "x-device-token": device })).status).toBe(200);
    expect(await env.DB.prepare("SELECT COUNT(*) AS n FROM calendar_channels WHERE device_token = ?1").bind(device).first()).toEqual({ n: 0 });
    expect(world.calls).toEqual([]);
  });

  it("still deletes when Google refuses to stop a channel", async () => {
    const person = await signInAs(nextSub());
    const device = "ff".repeat(32);
    await env.DB.prepare("INSERT INTO calendar_channels (id, token_hash, resource_id, device_token, environment, expires_at, created_at) VALUES (?1, 'h', 'r', ?2, 'production', ?3, ?3)")
      .bind("55555555-5555-4555-8555-555555555223", device, Date.now() + DAY)
      .run();
    stubWorld({ google: () => new Response("{}", { status: 401 }) });
    captureConsole();
    const response = await deleteAccount(person.bearer, { "x-device-token": device, "x-google-token": GOOGLE_TOKEN });
    expect(response.status).toBe(200);
    expect((await holdings(person.userId, device)).user).toBe(0);
  });
});

describe("delete and relink: the day's AI search is kept (hard rule: no repeat search)", () => {
  const goodAnswer: AnthropicReply = () => new Response(JSON.stringify(anthropicBody(modelJson())), { status: 200, headers: { "content-type": "application/json" } });

  it("refuses the same subscription's second search of the day on a new account, with no call to Anthropic", async () => {
    const sub = nextSub();
    const first = await signInAs(sub);
    const otid = nextTransactionId();
    await insertRow(first.userId, { originalTransactionId: otid });
    // The day's search, run for real.
    let world = stubOutbound({ anthropic: goodAnswer });
    expect((await discover(first.bearer)).status).toBe(200);
    expect(world.anthropicCalls).toHaveLength(1);
    vi.restoreAllMocks();

    stubWorld();
    expect((await deleteAccount(first.bearer)).status).toBe(200);
    vi.restoreAllMocks();

    // The same person signs in again (a new account) and the same subscription is linked to it.
    const second = await signInAs(sub);
    expect(second.userId).not.toBe(first.userId);
    await insertRow(second.userId, { originalTransactionId: otid });
    world = stubOutbound({ anthropic: goodAnswer });
    const response = await discover(second.bearer);
    expect(response.status).toBe(429);
    expect(await response.json()).toEqual({ error: "daily_limit_reached", message: "Today's AI search has already been used. Try again tomorrow" });
    expect(Number(response.headers.get("retry-after"))).toBeGreaterThan(0);
    expect(world.anthropicCalls).toHaveLength(0);
    expect(await env.DB.prepare("SELECT COUNT(*) AS n FROM ai_searches WHERE user_id = ?1").bind(second.userId).first()).toEqual({ n: 0 });
  });

  it("counts a given-back (released) day too, and leaves other subscriptions and accounts free", async () => {
    const first = await signInAs(nextSub());
    const otid = nextTransactionId();
    await insertRow(first.userId, { originalTransactionId: otid });
    await env.DB.prepare("INSERT INTO ai_searches (user_id, day, state, result, created_at, updated_at, give_backs) VALUES (?1, ?2, 'released', NULL, ?3, ?3, 1)")
      .bind(first.userId, utcDay(Date.now()), Date.now())
      .run();
    stubWorld();
    expect((await deleteAccount(first.bearer)).status).toBe(200);
    vi.restoreAllMocks();

    const relinked = await signInAs(nextSub());
    await insertRow(relinked.userId, { originalTransactionId: otid });
    let world = stubOutbound({ anthropic: goodAnswer });
    expect((await discover(relinked.bearer)).status).toBe(429);
    expect(world.anthropicCalls).toHaveLength(0);
    vi.restoreAllMocks();

    // Another subscription is not marked.
    const fresh = await signInAs(nextSub());
    await insertRow(fresh.userId);
    world = stubOutbound({ anthropic: goodAnswer });
    expect((await discover(fresh.bearer)).status).toBe(200);
    expect(world.anthropicCalls).toHaveLength(1);
  });

  it("writes no mark when the deleted account had not searched that day", async () => {
    const first = await signInAs(nextSub());
    const otid = nextTransactionId();
    await insertRow(first.userId, { originalTransactionId: otid });
    stubWorld();
    expect((await deleteAccount(first.bearer)).status).toBe(200);
    vi.restoreAllMocks();
    expect(await env.DB.prepare("SELECT COUNT(*) AS n FROM ai_search_marks WHERE id = ?1").bind(await markId(SECRET, otid, utcDay(Date.now()))).first()).toEqual({ n: 0 });
    const relinked = await signInAs(nextSub());
    await insertRow(relinked.userId, { originalTransactionId: otid });
    const world = stubOutbound({ anthropic: goodAnswer });
    expect((await discover(relinked.bearer)).status).toBe(200);
    expect(world.anthropicCalls).toHaveLength(1);
  });

  it("ignores an expired mark, and clears expired marks at the next deletion", async () => {
    const otid = nextTransactionId();
    const id = await markId(SECRET, otid, utcDay(Date.now()));
    await env.DB.prepare("INSERT INTO ai_search_marks (id, expires_at) VALUES (?1, ?2)").bind(id, Date.now() - 1).run();
    const person = await signInAs(nextSub());
    await insertRow(person.userId, { originalTransactionId: otid });
    const world = stubOutbound({ anthropic: goodAnswer });
    expect((await discover(person.bearer)).status).toBe(200);
    expect(world.anthropicCalls).toHaveLength(1);
    vi.restoreAllMocks();
    stubWorld();
    const someone = await signInAs(nextSub());
    expect((await deleteAccount(someone.bearer)).status).toBe(200);
    expect(await env.DB.prepare("SELECT COUNT(*) AS n FROM ai_search_marks WHERE id = ?1").bind(id).first()).toEqual({ n: 0 });
  });

  it("refuses the search (503, no call to Anthropic) when the marks cannot be read", async () => {
    const person = await signInAs(nextSub());
    await insertRow(person.userId);
    const real = env.DB;
    const db = new Proxy(real, {
      get(target, property) {
        if (property === "prepare")
          return (query: string) => {
            if (/ai_search_marks/.test(query)) throw new Error("D1 down (test)");
            return target.prepare(query);
          };
        const value = Reflect.get(target, property, target);
        return typeof value === "function" ? value.bind(target) : value;
      },
    });
    const world = stubOutbound({ anthropic: goodAnswer });
    const logs = captureConsole();
    const response = await discover(person.bearer, undefined, bindings({ DB: db }));
    expect(response.status).toBe(503);
    expect(world.anthropicCalls).toHaveLength(0);
    expect(logs.text()).toContain("ai-use-marks: could not check for a carried search");
    expect(logs.text()).not.toContain("D1 down");
  });
});

describe("the AI-use mark", () => {
  it("is keyed: the same transaction and day give another ID under another secret, and the ID is not the plain SHA-256", async () => {
    const otid = "2000000223000001";
    const day = "2026-11-27";
    const a = await markId(SECRET, otid, day);
    expect(a).toBe(await markId(SECRET, otid, day));
    expect(a).not.toBe(await markId(`${SECRET}-other`, otid, day));
    expect(a).not.toBe(await markId(SECRET, otid, "2026-11-28"));
    const plain = [...new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(`${otid}:${day}`)))].map((b) => b.toString(16).padStart(2, "0")).join("");
    expect(a).not.toBe(plain);
  });
});
