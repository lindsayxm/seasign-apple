import { applyD1Migrations } from "cloudflare:test";
import { env } from "cloudflare:workers";
import { drizzle } from "drizzle-orm/d1";
import { eq } from "drizzle-orm";
import { Hono } from "hono";
import { afterEach, beforeAll, beforeEach, describe, expect, it, vi } from "vitest";
import { app } from "../src/app.ts";
import { account, session, user, verification } from "../src/db/schema.ts";
import { AUTH_INVALID_REQUEST, AUTH_NOT_FOUND, AUTH_SIGN_IN_FAILED, AUTH_SIGN_OUT_FAILED, AUTH_TOKEN_USED, USED_TOKEN_IDENTIFIER, USED_TOKEN_MEMORY_MS } from "../src/routes/auth.ts";
import { SESSION_EXPIRES_IN, SESSION_UPDATE_AGE, accountEmail, createAuth } from "../src/auth.ts";
import { AUTH_UNAVAILABLE, SESSION_UNAVAILABLE, UNAUTHORIZED, requireSession, type SessionVariables } from "../src/lib/session.ts";
import { startWorker } from "./start-worker.ts";

startWorker();

// Sign in with Apple by native ID token, bearer sessions and the session
// helper (task 13). Apple is never reached: its key list
// (https://appleid.apple.com/auth/keys) is answered by a stubbed fetch with
// the public half of an RSA key made here, and the identity tokens are signed
// here with its private half, shaped like Apple's (RS256, kid in the header,
// iss/aud/sub/iat/exp, email claims as strings).

const APPLE_KEYS = "https://appleid.apple.com/auth/keys";
const ISSUER = "https://appleid.apple.com";
const BUNDLE_ID = "technology.artisan.seasign";
const KID = "TESTKID001";
const SUB = "001234.0a1b2c3d4e5f60718293a4b5c6d7e8f9.0420";
const EMAIL = "x7k2m9q4pz@privaterelay.appleid.com";
const BASE = "https://api.seasign.app";
const CLIENT_IP = "203.0.113.7";

let signingKey: CryptoKey;
let otherKey: CryptoKey;
let publicJwk: Record<string, unknown>;

const bytesToBase64url = (bytes: ArrayBuffer | Uint8Array) =>
  btoa(String.fromCharCode(...new Uint8Array(bytes)))
    .replace(/\+/g, "-")
    .replace(/\//g, "_")
    .replace(/=+$/, "");
const jsonToBase64url = (value: unknown) => bytesToBase64url(new TextEncoder().encode(JSON.stringify(value)));

const RSA = { name: "RSASSA-PKCS1-v1_5", modulusLength: 2048, publicExponent: new Uint8Array([1, 0, 1]), hash: "SHA-256" };

beforeAll(async () => {
  await applyD1Migrations(env.DB, env.TEST_MIGRATIONS);
  const pair = (await crypto.subtle.generateKey(RSA, true, ["sign", "verify"])) as CryptoKeyPair;
  const other = (await crypto.subtle.generateKey(RSA, true, ["sign", "verify"])) as CryptoKeyPair;
  signingKey = pair.privateKey;
  otherKey = other.privateKey;
  const jwk = (await crypto.subtle.exportKey("jwk", pair.publicKey)) as JsonWebKey;
  // The shape of an entry in Apple's key list.
  publicJwk = { kty: "RSA", kid: KID, use: "sig", alg: "RS256", n: jwk.n, e: jwk.e };
});

const nowSeconds = () => Math.floor(Date.now() / 1000);

/**
 * Makes each token unique: an identity token signs in only once (task 226),
 * and two tokens with the same claims in the same second would be the same
 * bytes. Apple's own tokens differ by iat, auth_time and nonce.
 */
let tokenSerial = 0;

/** The claims of a good identity token for the app, first sign-in (email present). */
function claims(extra: Record<string, unknown> = {}): Record<string, unknown> {
  const now = nowSeconds();
  return {
    test_serial: ++tokenSerial,
    iss: ISSUER,
    aud: BUNDLE_ID,
    sub: SUB,
    iat: now,
    exp: now + 600,
    auth_time: now,
    email: EMAIL,
    email_verified: "true",
    is_private_email: "true",
    nonce_supported: true,
    ...extra,
  };
}

/** Signs like Apple: RS256 over header.payload, kid in the header. */
async function idToken(payload: Record<string, unknown> = claims(), key: CryptoKey = signingKey, header: Record<string, unknown> = { alg: "RS256", kid: KID }) {
  const input = `${jsonToBase64url(header)}.${jsonToBase64url(payload)}`;
  const signature = await crypto.subtle.sign("RSASSA-PKCS1-v1_5", key, new TextEncoder().encode(input));
  return `${input}.${bytesToBase64url(signature)}`;
}

// ───────────────────────── outbound mock ─────────────────────────

function mockApple() {
  const calls: string[] = [];
  const spy = vi.spyOn(globalThis, "fetch").mockImplementation(async (input, init) => {
    const request = new Request(input, init);
    calls.push(request.url);
    if (request.url === APPLE_KEYS) return new Response(JSON.stringify({ keys: [publicJwk] }), { status: 200, headers: { "content-type": "application/json" } });
    return new Response("unexpected", { status: 500 });
  });
  return { calls, spy, keyFetches: () => calls.filter((url) => url === APPLE_KEYS).length };
}

/** An error as text with its own fields (Drizzle puts a query's params there) and its causes, as deep as they go. */
function errorText(error: Error, depth = 0): string {
  let fields = "";
  try {
    fields = JSON.stringify(error);
  } catch {
    fields = "";
  }
  const cause = (error as { cause?: unknown }).cause;
  const causeText = depth > 5 || cause === undefined ? "" : cause instanceof Error ? errorText(cause, depth + 1) : String(JSON.stringify(cause));
  return `${error.message} ${error.stack ?? ""} ${fields} ${causeText}`;
}

/** Every console line, flattened to text, so a test can say what was never printed. */
function captureConsole() {
  const lines: string[] = [];
  for (const level of ["log", "info", "warn", "error", "debug", "trace"] as const) {
    vi.spyOn(console, level).mockImplementation((...args: unknown[]) => {
      lines.push(args.map((arg) => (arg instanceof Error ? errorText(arg) : typeof arg === "string" ? arg : JSON.stringify(arg))).join(" "));
    });
  }
  return lines;
}

// ───────────────────────── helpers ─────────────────────────

const TEST_SECRET = env.BETTER_AUTH_SECRET;

function testEnv(extra: Record<string, unknown> = {}): CloudflareBindings {
  return { ...env, ...extra } as unknown as CloudflareBindings;
}

const db = () => drizzle(env.DB);

/** Rows in every table of the database (D1's and Cloudflare's own left out), so a test can say nothing was written. */
async function rowCounts(): Promise<Record<string, number>> {
  const tables = await env.DB.prepare("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE '\\_cf\\_%' ESCAPE '\\' AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\' AND name != 'd1_migrations'").all<{ name: string }>();
  const counts: Record<string, number> = {};
  for (const { name } of tables.results) {
    const row = await env.DB.prepare(`SELECT count(*) AS n FROM "${name}"`).first<{ n: number }>();
    counts[name] = row!.n;
  }
  return counts;
}

const post = (path: string, body: unknown, headers: Record<string, string> = {}) =>
  app.request(`${BASE}${path}`, { method: "POST", headers: { "content-type": "application/json", ...headers }, body: typeof body === "string" ? body : JSON.stringify(body) }, testEnv());

function signIn(token: string, bindings: CloudflareBindings = testEnv(), { nonce, base = BASE }: { nonce?: string; base?: string } = {}) {
  return app.request(
    `${base}/api/auth/sign-in/social`,
    {
      method: "POST",
      // A client address as Cloudflare and proxies give it, to show it is not kept.
      // (CF-Connecting-IP is left out: it would bring in the real rate limiter,
      // which test/rate-limit.test.ts covers.)
      headers: { "content-type": "application/json", "user-agent": "Seasign/1 CFNetwork", "x-forwarded-for": CLIENT_IP, "x-real-ip": CLIENT_IP },
      body: JSON.stringify({ provider: "apple", idToken: nonce === undefined ? { token } : { token, nonce } }),
    },
    bindings,
  );
}

/** A route behind the session helper, as the later /v1 routes will use it. */
const probe = new Hono<{ Bindings: CloudflareBindings; Variables: SessionVariables }>();
probe.get("/v1/probe", requireSession, (c) => c.json({ userId: c.get("userId") }));

const askProbe = (headers: Record<string, string> = {}, bindings: CloudflareBindings = testEnv()) => probe.request(`${BASE}/v1/probe`, { headers }, bindings);

beforeEach(async () => {
  await db().delete(verification);
  await db().delete(session);
  await db().delete(account);
  await db().delete(user);
});

afterEach(() => {
  vi.restoreAllMocks();
});

// ───────────────────────── tests ─────────────────────────

describe("the test setup", () => {
  it("gives the Worker a test-only auth secret through the Vitest config", () => {
    expect(typeof TEST_SECRET).toBe("string");
    expect(TEST_SECRET!.length).toBeGreaterThanOrEqual(32);
  });
});

describe("POST /api/auth/sign-in/social with an Apple ID token", () => {
  it("creates the user keyed by Apple's sub, keeps the token's email in apple_email, and returns a bearer session", async () => {
    const apple = mockApple();
    const response = await signIn(await idToken());
    expect(response.status).toBe(200);
    const body = (await response.json()) as { token: string; user: { id: string; email: string } };
    // Better Auth's own email column holds a value made from the sub, never a real address.
    expect(body.user.email).toBe(accountEmail(SUB));
    expect(JSON.stringify(body)).not.toContain(EMAIL);
    const bearer = response.headers.get("set-auth-token");
    expect(bearer).toBeTruthy();
    expect(apple.keyFetches()).toBe(1);

    const users = await db().select().from(user).all();
    expect(users).toHaveLength(1);
    expect(users[0]!.email).toBe(accountEmail(SUB));
    expect(users[0]!.appleEmail).toBe(EMAIL);
    expect(users[0]!.emailVerified).toBe(false);
    expect(users[0]!.id).toBe(body.user.id);

    const accounts = await db().select().from(account).all();
    expect(accounts).toHaveLength(1);
    expect(accounts[0]!.providerId).toBe("apple");
    expect(accounts[0]!.accountId).toBe(SUB);
    expect(accounts[0]!.userId).toBe(body.user.id);
    // The identity token is not kept once it has been checked.
    expect(accounts[0]!.idToken).toBeNull();
    expect(accounts[0]!.accessToken).toBeNull();
    expect(accounts[0]!.refreshToken).toBeNull();

    const sessions = await db().select().from(session).all();
    expect(sessions).toHaveLength(1);
    expect(sessions[0]!.userId).toBe(body.user.id);
    // No client address is stored with the session.
    expect(sessions[0]!.ipAddress || null).toBeNull();
    expect(JSON.stringify(sessions[0])).not.toContain(CLIENT_IP);
  });

  it("signs a returning user in without an email claim and keeps the stored Apple email", async () => {
    mockApple();
    const first = await signIn(await idToken());
    expect(first.status).toBe(200);
    const firstUser = ((await first.json()) as { user: { id: string } }).user.id;

    const { email: _email, email_verified: _verified, is_private_email: _private, ...withoutEmail } = claims();
    const second = await signIn(await idToken(withoutEmail));
    expect(second.status).toBe(200);
    const secondBody = (await second.json()) as { user: { id: string; email: string } };
    expect(secondBody.user.id).toBe(firstUser);
    expect(secondBody.user.email).toBe(accountEmail(SUB));

    const users = await db().select().from(user).all();
    expect(users).toHaveLength(1);
    expect(users[0]!.appleEmail).toBe(EMAIL);
    expect(await db().select().from(account).all()).toHaveLength(1);
    expect(await db().select().from(session).all()).toHaveLength(2);
  });

  it("a returning user whose token carries a changed email keeps the first one", async () => {
    mockApple();
    expect((await signIn(await idToken())).status).toBe(200);
    const second = await signIn(await idToken(claims({ email: "someone.else@example.com" })));
    expect(second.status).toBe(200);
    const users = await db().select().from(user).all();
    expect(users).toHaveLength(1);
    expect(users[0]!.appleEmail).toBe(EMAIL);
  });

  it("a user whose first token had no email gets the email from the first later token that has one", async () => {
    mockApple();
    const { email: _email, email_verified: _verified, is_private_email: _private, ...withoutEmail } = claims();
    const first = await signIn(await idToken(withoutEmail));
    expect(first.status).toBe(200);
    expect((await db().select().from(user).all())[0]!.appleEmail).toBeNull();
    expect((await signIn(await idToken(claims({ email: "First.Seen@Example.com" })))).status).toBe(200);
    expect((await signIn(await idToken(claims({ email: "later@example.com" })))).status).toBe(200);
    const users = await db().select().from(user).all();
    expect(users).toHaveLength(1);
    expect(users[0]!.email).toBe(accountEmail(SUB));
    expect(users[0]!.appleEmail).toBe("first.seen@example.com");
  });

  it("a refused token leaves a stored Apple email alone", async () => {
    mockApple();
    const { email: _email, email_verified: _verified, is_private_email: _private, ...withoutEmail } = claims();
    expect((await signIn(await idToken(withoutEmail))).status).toBe(200);
    expect((await signIn(await idToken(claims({ email: "forged@example.com" }), otherKey))).status).toBe(401);
    expect((await db().select().from(user).all())[0]!.appleEmail).toBeNull();
  });

  // Each refused token is the good one with exactly one thing changed, and
  // each test checks that the key list was fetched, so a refusal cannot come
  // from a broken fixture before verification ran.
  const refused: [string, () => Promise<string>][] = [
    ["a wrong audience", () => idToken(claims({ aud: "technology.artisan.other" }))],
    ["the Services ID style audience of another app", () => idToken(claims({ aud: `${BUNDLE_ID}.web` }))],
    ["a wrong issuer", () => idToken(claims({ iss: "https://appleid.example.com" }))],
    ["a signature by another key under Apple's kid", () => idToken(claims(), otherKey)],
    ["an expired token", () => idToken(claims({ iat: nowSeconds() - 900, exp: nowSeconds() - 120 }))],
    ["a token issued more than an hour ago", () => idToken(claims({ iat: nowSeconds() - 3700, exp: nowSeconds() + 600 }))],
  ];

  for (const [name, make] of refused) {
    it(`refuses ${name} with 401 and creates nothing`, async () => {
      const apple = mockApple();
      const before = await rowCounts();
      const response = await signIn(await make());
      expect(response.status).toBe(401);
      expect(response.headers.get("set-auth-token")).toBeNull();
      expect(apple.keyFetches()).toBe(1);
      expect(await db().select().from(user).all()).toHaveLength(0);
      // Nothing in any table, verification included.
      expect(await rowCounts()).toEqual(before);
    });
  }

  it("refuses a token signed with HS256 and the key list's key id", async () => {
    mockApple();
    const header = jsonToBase64url({ alg: "HS256", kid: KID });
    const payload = jsonToBase64url(claims());
    const response = await signIn(`${header}.${payload}.${bytesToBase64url(new Uint8Array(32))}`);
    expect(response.status).toBe(401);
    expect(await db().select().from(user).all()).toHaveLength(0);
  });

  it("checks the nonce when the phone sends one: the same nonce or its SHA-256 hex in the token passes, another is refused", async () => {
    mockApple();
    const raw = "n-0S6_WzA2Mj";
    const hashed = [...new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(raw)))].map((byte) => byte.toString(16).padStart(2, "0")).join("");
    // Apple puts the SHA-256 of the app's nonce in the token when the app hashed it for the request.
    expect((await signIn(await idToken(claims({ nonce: raw })), testEnv(), { nonce: raw })).status).toBe(200);
    expect((await signIn(await idToken(claims({ nonce: hashed })), testEnv(), { nonce: raw })).status).toBe(200);
    expect((await signIn(await idToken(claims({ nonce: raw })), testEnv(), { nonce: "a-different-nonce" })).status).toBe(401);
    expect((await signIn(await idToken(), testEnv(), { nonce: raw })).status).toBe(401);
  });

  it("does not check a nonce the phone does not send", async () => {
    mockApple();
    expect((await signIn(await idToken(claims({ nonce: "n-0S6_WzA2Mj" })))).status).toBe(200);
  });

  it("works the same on the local dev origin the Debug app calls (http://localhost:8787)", async () => {
    mockApple();
    const response = await signIn(await idToken(), testEnv(), { base: "http://localhost:8787" });
    expect(response.status).toBe(200);
    const bearer = response.headers.get("set-auth-token")!;
    expect(bearer).toBeTruthy();
    const asked = await probe.request("http://localhost:8787/v1/probe", { headers: { authorization: `Bearer ${bearer}` } }, testEnv());
    expect(asked.status).toBe(200);
  });

  it("offers no web redirect flow: without an ID token there is no authorize URL", async () => {
    const apple = mockApple();
    const response = await app.request(
      `${BASE}/api/auth/sign-in/social`,
      { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ provider: "apple" }) },
      testEnv(),
    );
    expect(response.status).toBe(400);
    const text = await response.text();
    expect(JSON.parse(text)).toEqual(AUTH_INVALID_REQUEST);
    expect(text).not.toContain("appleid.apple.com/auth/authorize");
    expect(response.headers.get("location")).toBeNull();
    expect(apple.calls).toHaveLength(0);
    // Better Auth's redirect flow would have written a state row first.
    expect(await db().select().from(verification).all()).toHaveLength(0);
  });

  it("answers 503 and creates nothing when the auth secret is not set", async () => {
    const apple = mockApple();
    const response = await signIn(await idToken(), testEnv({ BETTER_AUTH_SECRET: undefined }));
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual(AUTH_UNAVAILABLE);
    expect(apple.calls).toHaveLength(0);
    expect(await db().select().from(user).all()).toHaveLength(0);
  });

  it("answers 503 when the auth secret is too short to be a real one", async () => {
    mockApple();
    const response = await signIn(await idToken(), testEnv({ BETTER_AUTH_SECRET: "short" }));
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual(AUTH_UNAVAILABLE);
  });

  it("never prints the email, the identity token or the session token", async () => {
    mockApple();
    const lines = captureConsole();
    const good = await idToken();
    const response = await signIn(good);
    const bearer = response.headers.get("set-auth-token")!;
    const body = (await response.json()) as { token: string };
    await signIn(await idToken(claims({ aud: "technology.artisan.other" })));
    await signIn(await idToken(claims(), otherKey));
    await signIn(await idToken(claims({ iat: nowSeconds() - 900, exp: nowSeconds() - 120 })));
    await askProbe({ authorization: `Bearer ${bearer}` });
    await askProbe({ authorization: "Bearer not-a-session" });
    const printed = lines.join("\n");
    for (const secret of [EMAIL, good, good.split(".")[2]!, bearer, body.token, TEST_SECRET!]) {
      expect(printed).not.toContain(secret);
    }
  });
});

describe("an account is Apple's sub, never the email", () => {
  const OTHER_SUB = "009876.ffeeddccbbaa99887766554433221100.0311";

  for (const [name, email] of [
    ["the same email", EMAIL],
    ["the same email in another letter case", EMAIL.toUpperCase()],
  ] as const) {
    it(`a different Apple account with ${name} gets its own user and never the first user's session`, async () => {
      mockApple();
      const first = await signIn(await idToken());
      expect(first.status).toBe(200);
      const firstUser = ((await first.json()) as { user: { id: string } }).user.id;

      const second = await signIn(await idToken(claims({ sub: OTHER_SUB, email })));
      expect(second.status).toBe(200);
      const secondBody = (await second.json()) as { user: { id: string } };
      expect(secondBody.user.id).not.toBe(firstUser);

      // The second person's bearer token reaches requireSession as the second user.
      const bearer = second.headers.get("set-auth-token")!;
      const asked = await askProbe({ authorization: `Bearer ${bearer}` });
      expect(await asked.json()).toEqual({ userId: secondBody.user.id });

      const users = await db().select().from(user).all();
      expect(users).toHaveLength(2);
      const accounts = await db().select().from(account).all();
      expect(accounts).toHaveLength(2);
      expect(accounts.find((row) => row.accountId === SUB)!.userId).toBe(firstUser);
      expect(accounts.find((row) => row.accountId === OTHER_SUB)!.userId).toBe(secondBody.user.id);
      // No session of the first user was made by the second sign-in.
      const sessions = await db().select().from(session).all();
      expect(sessions.filter((row) => row.userId === firstUser)).toHaveLength(1);
    });
  }

  it("two subs that differ only in letter case are two users", async () => {
    mockApple();
    const lower = "001234.abcdef0123456789abcdef0123456789.0420";
    const upper = "001234.ABCDEF0123456789abcdef0123456789.0420";
    expect(accountEmail(lower)).not.toBe(accountEmail(upper));
    const first = await signIn(await idToken(claims({ sub: lower })));
    const second = await signIn(await idToken(claims({ sub: upper })));
    expect(first.status).toBe(200);
    expect(second.status).toBe(200);
    const firstId = ((await first.json()) as { user: { id: string } }).user.id;
    const secondId = ((await second.json()) as { user: { id: string } }).user.id;
    expect(secondId).not.toBe(firstId);
    expect(await db().select().from(user).all()).toHaveLength(2);
  });

  it("ASCII subs map as before the non-ASCII escape (task 226): existing users keep their email", () => {
    const before = (sub: string) => `${sub.replace(/[A-Z_]/g, (char) => `_${char.toLowerCase()}`)}@apple.seasign.invalid`;
    for (const sub of [SUB, "001234.ABCDEF0123456789abcdef0123456789.0420", "a_B__c-+.~!", "_-41-", "Z"]) expect(accountEmail(sub), sub).toBe(before(sub));
  });

  it("subs outside ASCII that lower-case alike get distinct emails and are two users (task 226)", async () => {
    // É/é fold together under toLowerCase, as do the Kelvin sign and K.
    const pairs = [["001234.É.0420", "001234.é.0420"], ["001234.K.0420", "001234.K.0420"], ["001234.K.0420", "001234.k.0420"], ["001234._-e9-.0420", "001234.é.0420"]];
    for (const [a, b] of pairs) {
      expect(accountEmail(a!), `${a} ${b}`).not.toBe(accountEmail(b!));
      expect(accountEmail(a!).toLowerCase()).not.toBe(accountEmail(b!).toLowerCase());
    }
    expect(accountEmail("\u{1F600}")).toBe("_-1f600-@apple.seasign.invalid");
    mockApple();
    const first = await signIn(await idToken(claims({ sub: "001234.É.0420" })));
    const second = await signIn(await idToken(claims({ sub: "001234.é.0420" })));
    expect([first.status, second.status]).toEqual([200, 200]);
    expect(await db().select().from(user).all()).toHaveLength(2);
  });

  it("the stored Apple email is never sent back: not on a later sign-in, not by get-session", async () => {
    mockApple();
    expect((await signIn(await idToken())).status).toBe(200);
    expect((await db().select().from(user).all())[0]!.appleEmail).toBe(EMAIL);
    const { email: _email, email_verified: _verified, is_private_email: _private, ...withoutEmail } = claims();
    const again = await signIn(await idToken(withoutEmail));
    const bearer = again.headers.get("set-auth-token")!;
    expect(await again.text()).not.toContain(EMAIL);
    const read = await app.request(`${BASE}/api/auth/get-session`, { headers: { authorization: `Bearer ${bearer}` } }, testEnv());
    expect(read.status).toBe(200);
    expect(await read.text()).not.toContain(EMAIL);
  });

  it("a failed write of the Apple email still serves the sign-in, logging a fixed line without the address", async () => {
    mockApple();
    const lines = captureConsole();
    const real = env.DB;
    const failing = new Proxy(real, {
      get(target, prop) {
        if (prop === "prepare")
          return (sql: string) => {
            if (sql.includes("SET apple_email")) throw new Error("D1 is down");
            return target.prepare(sql);
          };
        const value = Reflect.get(target, prop);
        return typeof value === "function" ? value.bind(target) : value;
      },
    });
    const response = await signIn(await idToken(), testEnv({ DB: failing }));
    expect(response.status).toBe(200);
    expect(response.headers.get("set-auth-token")).toBeTruthy();
    expect((await db().select().from(user).all())[0]!.appleEmail).toBeNull();
    expect(lines).toContain("auth: could not record the Apple email; sign-in served");
    expect(lines.join("\n")).not.toContain(EMAIL);
    // The next sign-in with an email fills it in.
    expect((await signIn(await idToken())).status).toBe(200);
    expect((await db().select().from(user).all())[0]!.appleEmail).toBe(EMAIL);
  });
});

describe("Apple's key list and token header", () => {
  it("refuses with 401 when Apple's key list answers an error", async () => {
    vi.spyOn(globalThis, "fetch").mockImplementation(async () => new Response("down", { status: 503 }));
    expect((await signIn(await idToken())).status).toBe(401);
    expect(await db().select().from(user).all()).toHaveLength(0);
  });

  it("refuses with 401 when Apple's key list cannot be reached", async () => {
    vi.spyOn(globalThis, "fetch").mockImplementation(async () => {
      throw new TypeError("network down");
    });
    expect((await signIn(await idToken())).status).toBe(401);
    expect(await db().select().from(user).all()).toHaveLength(0);
  });

  it("refuses an unsigned token (alg none)", async () => {
    mockApple();
    const token = `${jsonToBase64url({ alg: "none", kid: KID })}.${jsonToBase64url(claims())}.`;
    expect((await signIn(token)).status).toBe(401);
    expect(await db().select().from(user).all()).toHaveLength(0);
  });

  it("refuses a token whose kid is not in Apple's key list", async () => {
    const apple = mockApple();
    const response = await signIn(await idToken(claims(), signingKey, { alg: "RS256", kid: "NOT-IN-LIST" }));
    expect(response.status).toBe(401);
    expect(apple.keyFetches()).toBe(1);
    expect(await db().select().from(user).all()).toHaveLength(0);
  });
});

describe("/api/auth/* lets through only the phone's three calls", () => {
  it("refuses sign-in without an ID token before Better Auth runs, writing nothing anywhere", async () => {
    const apple = mockApple();
    const before = await rowCounts();
    for (const body of [
      { provider: "apple" },
      { provider: "apple", idToken: {} },
      { provider: "apple", idToken: { token: "" } },
      { provider: "apple", idToken: { token: 42 } },
      { provider: "apple", additionalData: { junk: "x".repeat(10_000) } },
      { provider: "google", idToken: { token: "a.b.c" } },
      { idToken: { token: "a.b.c" } },
      [],
      "null",
      "not json",
    ]) {
      const response = await post("/api/auth/sign-in/social", body);
      expect(response.status, JSON.stringify(body).slice(0, 60)).toBe(400);
      expect(await response.json()).toEqual(AUTH_INVALID_REQUEST);
    }
    const notJson = await app.request(`${BASE}/api/auth/sign-in/social`, { method: "POST", headers: { "content-type": "text/plain" }, body: JSON.stringify({ provider: "apple", idToken: { token: "a.b.c" } }) }, testEnv());
    expect(notJson.status).toBe(400);
    expect(await rowCounts()).toEqual(before);
    expect(apple.calls).toHaveLength(0);
  });

  it("passes on only the provider and the ID token: extra fields write nothing more", async () => {
    mockApple();
    const response = await post("/api/auth/sign-in/social", {
      provider: "apple",
      idToken: { token: await idToken(), accessToken: "junk-access", refreshToken: "junk-refresh" },
      callbackURL: "https://evil.example/",
      additionalData: { junk: "x".repeat(10_000) },
      requestSignUp: true,
    });
    expect(response.status).toBe(200);
    expect(response.headers.get("location")).toBeNull();
    // No state row of Better Auth's redirect flow: the one row is the mark that this token was used.
    expect((await db().select().from(verification).all()).map((row) => row.identifier)).toEqual([USED_TOKEN_IDENTIFIER]);
    const rows = await db().select().from(account).all();
    expect(rows[0]!.accessToken).toBeNull();
    expect(rows[0]!.refreshToken).toBeNull();
  });

  it("answers 404 for every other Better Auth endpoint, signed in or not, writing nothing", async () => {
    mockApple();
    const signedIn = await signIn(await idToken());
    const bearer = signedIn.headers.get("set-auth-token")!;
    const before = await rowCounts();
    const calls: [string, string, unknown?][] = [
      ["GET", "/api/auth/ok"],
      ["GET", "/api/auth/sign-in/social"],
      ["GET", "/api/auth/callback/apple?code=x&state=y"],
      ["POST", "/api/auth/callback/apple", "code=x&state=y"],
      ["POST", "/api/auth/link-social", { provider: "apple", idToken: { token: "a.b.c" } }],
      ["POST", "/api/auth/link-social", { provider: "apple" }],
      ["POST", "/api/auth/update-user", { name: "x".repeat(1000), image: "https://evil.example/x.png" }],
      ["POST", "/api/auth/sign-up/email", { email: "a@example.com", password: "password1234", name: "A" }],
      ["POST", "/api/auth/sign-in/email", { email: "a@example.com", password: "password1234" }],
      ["GET", "/api/auth/list-sessions"],
      ["POST", "/api/auth/revoke-sessions", {}],
      ["POST", "/api/auth/delete-user", {}],
      ["GET", "/api/auth/list-accounts"],
      ["POST", "/api/auth/unlink-account", { providerId: "apple" }],
      ["GET", "/api/auth/get-session/extra"],
      ["GET", "/api/auth/"],
      ["GET", "/api/auth"],
    ];
    for (const [method, path, body] of calls) {
      for (const headers of [{}, { authorization: `Bearer ${bearer}` }] as Record<string, string>[]) {
        const init: RequestInit = { method, headers: { ...headers, ...(body === undefined ? {} : { "content-type": typeof body === "string" ? "application/x-www-form-urlencoded" : "application/json" }) } };
        if (body !== undefined) init.body = typeof body === "string" ? body : JSON.stringify(body);
        const response = await app.request(`${BASE}${path}`, init, testEnv());
        expect(response.status, `${method} ${path}`).toBe(404);
        expect(await response.json()).toEqual(AUTH_NOT_FOUND);
      }
    }
    expect(await rowCounts()).toEqual(before);
  });

  it("routes on the exact path: other spellings are 404, and Better Auth only ever sees the fixed path", async () => {
    mockApple();
    const token = await idToken();
    const body = { provider: "apple", idToken: { token } };
    const before = await rowCounts();
    for (const path of ["/api/auth/sign-in/social/", "/api/auth//sign-in/social", "/api/auth/sign-in%2Fsocial", "/api/auth/sign-in/social;x"]) {
      const response = await post(path, body);
      expect(response.status, path).toBe(404);
      expect(await response.json()).toEqual(AUTH_NOT_FOUND);
    }
    expect(await rowCounts()).toEqual(before);
    // `%2D` is `-` by URL rules (an encoded unreserved character), so Hono
    // routes it to the sign-in handler, which forwards the fixed path: the plain sign-in.
    expect((await post("/api/auth/sign%2Din/social", body)).status).toBe(200);
    // A query string is dropped on the way to Better Auth: the plain sign-in
    // happens (with a fresh token: each signs in once).
    const withQuery = await post("/api/auth/sign-in/social?callbackURL=https://evil.example/&disableRedirect=false", { provider: "apple", idToken: { token: await idToken() } });
    expect(withQuery.status).toBe(200);
    expect(withQuery.headers.get("location")).toBeNull();
    const bearer = withQuery.headers.get("set-auth-token")!;
    const read = await app.request(`${BASE}/api/auth/get-session?disableCookieCache=true&disableRefresh=true`, { headers: { authorization: `Bearer ${bearer}` } }, testEnv());
    expect(read.status).toBe(200);
    expect(await read.json()).not.toBeNull();
  });

  it("refuses a body over 64 KB with the fixed 400 before it reaches Better Auth", async () => {
    const apple = mockApple();
    const before = await rowCounts();
    const response = await post("/api/auth/sign-in/social", { provider: "apple", idToken: { token: "x".repeat(70 * 1024) } });
    expect(response.status).toBe(400);
    expect(await response.json()).toEqual({ error: "invalid_request", message: "The request body is too large" });
    expect(apple.calls).toHaveLength(0);
    expect(await rowCounts()).toEqual(before);
  });

  it("sets no cookie: the sign-in answer carries set-auth-token and no Set-Cookie", async () => {
    mockApple();
    const response = await signIn(await idToken());
    expect(response.status).toBe(200);
    expect(response.headers.get("set-auth-token")).toBeTruthy();
    expect(response.headers.get("set-cookie")).toBeNull();
  });

  it("reads the session from the bearer token only: get-session ignores a cookie", async () => {
    mockApple();
    const signedIn = await signIn(await idToken());
    const bearer = signedIn.headers.get("set-auth-token")!;
    const userId = ((await signedIn.json()) as { user: { id: string } }).user.id;
    const withBearer = await app.request(`${BASE}/api/auth/get-session`, { headers: { authorization: `Bearer ${bearer}` } }, testEnv());
    expect(withBearer.status).toBe(200);
    expect(((await withBearer.json()) as { user: { id: string } }).user.id).toBe(userId);
    expect(withBearer.headers.get("set-cookie")).toBeNull();
    for (const name of ["better-auth.session_token", "__Secure-better-auth.session_token"]) {
      const withCookie = await app.request(`${BASE}/api/auth/get-session`, { headers: { cookie: `${name}=${encodeURIComponent(bearer)}` } }, testEnv());
      expect(await withCookie.json(), name).toBeNull();
    }
  });

  it("signs out with the bearer token even when the phone also sends a cookie and no Origin", async () => {
    mockApple();
    const signedIn = await signIn(await idToken());
    const bearer = signedIn.headers.get("set-auth-token")!;
    const out = await app.request(
      `${BASE}/api/auth/sign-out`,
      { method: "POST", headers: { authorization: `Bearer ${bearer}`, cookie: `__Secure-better-auth.session_token=${encodeURIComponent(bearer)}` } },
      testEnv(),
    );
    expect(out.status).toBe(200);
    expect(out.headers.get("set-cookie")).toBeNull();
    expect(await db().select().from(session).all()).toHaveLength(0);
  });
});

/** env.DB, except that a statement whose SQL matches `fail` throws, `times` times. */
function dbFailing(fail: RegExp, times = 1) {
  let left = times;
  const real = env.DB;
  return new Proxy(real, {
    get(target, prop) {
      if (prop === "prepare")
        return (sql: string) => {
          if (left > 0 && fail.test(sql)) {
            left--;
            throw new Error("D1 failed (test)");
          }
          return target.prepare(sql);
        };
      const value = Reflect.get(target, prop);
      return typeof value === "function" ? value.bind(target) : value;
    },
  });
}

/**
 * env.DB, except that a statement whose SQL matches `fail` fails when it runs
 * (not when it is prepared), as a real D1 error does: Drizzle then wraps it
 * in an error that lists the query's parameters.
 */
function dbFailingOnRun(fail: RegExp) {
  const wrap = (statement: D1PreparedStatement): D1PreparedStatement =>
    new Proxy(statement, {
      get(target, prop) {
        if (prop === "bind") return (...values: unknown[]) => wrap(target.bind(...values));
        if (prop === "run" || prop === "all" || prop === "first" || prop === "raw") return async () => Promise.reject(new Error("D1_ERROR: failed (test)"));
        const value = Reflect.get(target, prop);
        return typeof value === "function" ? value.bind(target) : value;
      },
    });
  return new Proxy(env.DB, {
    get(target, prop) {
      if (prop === "prepare") return (sql: string) => (fail.test(sql) ? wrap(target.prepare(sql)) : target.prepare(sql));
      const value = Reflect.get(target, prop);
      return typeof value === "function" ? value.bind(target) : value;
    },
  });
}

const ACCOUNT_INSERT = /insert into "account"/i;

/**
 * env.DB, except that after the first statement matching `match` has
 * finished, `between` runs before its result reaches the caller: a second
 * request made to order in that gap. `base` is the database it wraps (another
 * test double, for example; task 234).
 */
function dbPausingAfter(match: RegExp, between: () => Promise<void>, base: D1Database = env.DB) {
  let paused = false;
  const wrap = (statement: D1PreparedStatement): D1PreparedStatement =>
    new Proxy(statement, {
      get(target, prop) {
        if (prop === "bind") return (...values: unknown[]) => wrap(target.bind(...values));
        if (prop === "run" || prop === "all" || prop === "first" || prop === "raw")
          return async (...args: unknown[]) => {
            const result = await (target[prop] as (...a: unknown[]) => Promise<unknown>).apply(target, args);
            if (!paused) {
              paused = true;
              await between();
            }
            return result;
          };
        const value = Reflect.get(target, prop);
        return typeof value === "function" ? value.bind(target) : value;
      },
    });
  return new Proxy(base, {
    get(target, prop) {
      if (prop === "prepare") return (sql: string) => (match.test(sql) ? wrap(target.prepare(sql)) : target.prepare(sql));
      const value = Reflect.get(target, prop);
      return typeof value === "function" ? value.bind(target) : value;
    },
  });
}

describe("a first sign-in cut off between the user and the account row", () => {
  it("D1 enforces the session's foreign key to user (task 234: a sign-in whose session comes after a refused replay's cleanup fails once)", async () => {
    await expect(
      env.DB.prepare("INSERT INTO session (id, expires_at, token, created_at, updated_at, user_id) VALUES ('s1', 0, 't1', 0, 0, 'no-such-user')").run(),
    ).rejects.toThrow(/FOREIGN KEY/i);
  });

  it("D1 enforces the account's foreign key to user (the cleanup's safety rests on it)", async () => {
    await expect(
      env.DB.prepare("INSERT INTO account (id, account_id, provider_id, user_id, updated_at) VALUES ('a1', 'x', 'apple', 'no-such-user', 0)").run(),
    ).rejects.toThrow(/FOREIGN KEY/i);
  });

  it("does not lock the Apple ID out: the next valid sign-in succeeds", async () => {
    mockApple();
    const cut = await signIn(await idToken(), testEnv({ DB: dbFailing(ACCOUNT_INSERT) }));
    expect(cut.status).toBeGreaterThanOrEqual(400);
    // The half-made state: a user with this sub's account email and no account.
    expect(await db().select().from(user).all()).toHaveLength(1);
    expect(await db().select().from(account).all()).toHaveLength(0);

    const next = await signIn(await idToken());
    expect(next.status).toBe(200);
    const body = (await next.json()) as { user: { id: string } };
    const users = await db().select().from(user).all();
    expect(users).toHaveLength(1);
    expect(users[0]!.id).toBe(body.user.id);
    expect(users[0]!.email).toBe(accountEmail(SUB));
    expect(users[0]!.appleEmail).toBe(EMAIL);
    const accounts = await db().select().from(account).all();
    expect(accounts).toHaveLength(1);
    expect(accounts[0]!.userId).toBe(body.user.id);
  });

  it("a first sign-in whose new user is removed by a second one in the middle fails once and leaves nothing half-made", async () => {
    mockApple();
    let second: Response | undefined;
    const first = await signIn(
      await idToken(),
      testEnv({
        DB: dbPausingAfter(/insert into "user"/i, async () => {
          // In the gap between this request's user insert and its account insert.
          expect(await db().select().from(account).all()).toHaveLength(0);
          second = await signIn(await idToken());
        }),
      }),
    );
    expect(second!.status).toBe(200);
    expect(first.status).not.toBe(200);
    expect(first.headers.get("set-auth-token")).toBeNull();
    const secondId = ((await second!.json()) as { user: { id: string } }).user.id;
    expect((await db().select().from(user).all()).map((row) => row.id)).toEqual([secondId]);
    expect((await db().select().from(account).all()).map((row) => row.userId)).toEqual([secondId]);
    expect((await db().select().from(session).all()).map((row) => row.userId)).toEqual([secondId]);
    const dangling = await env.DB.prepare("SELECT count(*) AS n FROM account WHERE user_id NOT IN (SELECT id FROM user)").first<{ n: number }>();
    expect(dangling!.n).toBe(0);
    const next = await signIn(await idToken());
    expect(next.status).toBe(200);
    expect(((await next.json()) as { user: { id: string } }).user.id).toBe(secondId);
  });

  it("a failed check for a half-made user still serves an ordinary sign-in, logging a fixed line", async () => {
    mockApple();
    const lines = captureConsole();
    const response = await signIn(await idToken(), testEnv({ DB: dbFailing(/DELETE FROM user WHERE email/) }));
    expect(response.status).toBe(200);
    expect(lines).toContain("auth: could not check for a half-made user; sign-in continues");
    expect(lines.join("\n")).not.toContain(EMAIL);
  });

  it("a forged or refused token for that sub deletes nothing", async () => {
    mockApple();
    await signIn(await idToken(), testEnv({ DB: dbFailing(ACCOUNT_INSERT) }));
    const orphan = (await db().select().from(user).all())[0]!;
    for (const token of [
      await idToken(claims(), otherKey),
      await idToken(claims({ aud: "technology.artisan.other" })),
      await idToken(claims({ iat: nowSeconds() - 900, exp: nowSeconds() - 120 })),
      `${jsonToBase64url({ alg: "none", kid: KID })}.${jsonToBase64url(claims())}.`,
    ]) {
      expect((await signIn(token)).status).toBe(401);
      expect(await db().select().from(user).all()).toEqual([orphan]);
    }
  });

  it("never touches another sub's user, half-made or whole", async () => {
    mockApple();
    const OTHER = "005555.0123456789abcdef0123456789abcdef.0101";
    await signIn(await idToken(claims({ sub: OTHER })), testEnv({ DB: dbFailing(ACCOUNT_INSERT) }));
    const whole = await signIn(await idToken(claims({ sub: "007777.fedcba9876543210fedcba9876543210.0202" })));
    expect(whole.status).toBe(200);
    const wholeId = ((await whole.json()) as { user: { id: string } }).user.id;
    expect((await signIn(await idToken())).status).toBe(200);
    const emails = (await db().select().from(user).all()).map((row) => row.email).sort();
    expect(emails).toEqual([accountEmail(OTHER), accountEmail("007777.fedcba9876543210fedcba9876543210.0202"), accountEmail(SUB)].sort());
    expect((await db().select().from(user).where(eq(user.id, wholeId)).all())).toHaveLength(1);
  });

  it("never deletes a user that has an account row, so a returning user keeps the same id", async () => {
    mockApple();
    const first = await signIn(await idToken());
    const id = ((await first.json()) as { user: { id: string } }).user.id;
    for (let i = 0; i < 3; i++) {
      const again = await signIn(await idToken());
      expect(((await again.json()) as { user: { id: string } }).user.id).toBe(id);
    }
    expect(await db().select().from(user).all()).toHaveLength(1);
  });

  it("concurrent first sign-ins of one sub end with one user and one account, and the next sign-in works", async () => {
    mockApple();
    const answers = await Promise.all([1, 2, 3].map(async () => signIn(await idToken())));
    expect(answers.some((answer) => answer.status === 200)).toBe(true);
    const next = await signIn(await idToken());
    expect(next.status).toBe(200);
    const id = ((await next.json()) as { user: { id: string } }).user.id;
    const users = await db().select().from(user).all();
    expect(users.map((row) => row.id)).toEqual([id]);
    const accounts = await db().select().from(account).all();
    expect(accounts.map((row) => row.userId)).toEqual([id]);
  });
});

describe("limits and answers on /api/auth/*", () => {
  it("every answer says Cache-Control: no-store", async () => {
    mockApple();
    const signedIn = await signIn(await idToken());
    const bearer = signedIn.headers.get("set-auth-token")!;
    const answers = [
      signedIn,
      await signIn(await idToken(claims(), otherKey)),
      await post("/api/auth/sign-in/social", { provider: "apple" }),
      await app.request(`${BASE}/api/auth/get-session`, { headers: { authorization: `Bearer ${bearer}` } }, testEnv()),
      await app.request(`${BASE}/api/auth/ok`, {}, testEnv()),
      await app.request(`${BASE}/api/auth/sign-out`, { method: "POST", headers: { authorization: `Bearer ${bearer}` } }, testEnv()),
      await signIn(await idToken(), testEnv({ BETTER_AUTH_SECRET: undefined })),
    ];
    for (const answer of answers) expect(answer.headers.get("cache-control"), String(answer.status)).toBe("no-store");
  });

  it("refuses a token over 8192 characters and a nonce over 512 before Better Auth runs", async () => {
    const apple = mockApple();
    const before = await rowCounts();
    const good = await idToken();
    expect((await post("/api/auth/sign-in/social", { provider: "apple", idToken: { token: `${good}${"A".repeat(8193 - good.length)}` } })).status).toBe(400);
    expect((await post("/api/auth/sign-in/social", { provider: "apple", idToken: { token: good, nonce: "n".repeat(513) } })).status).toBe(400);
    expect((await post("/api/auth/sign-in/social", { provider: "apple", idToken: { token: good, nonce: "" } })).status).toBe(400);
    expect(apple.calls).toHaveLength(0);
    expect(await rowCounts()).toEqual(before);
    // At the limits it is accepted.
    const longNonce = "n".repeat(512);
    expect((await post("/api/auth/sign-in/social", { provider: "apple", idToken: { token: await idToken(claims({ nonce: longNonce })), nonce: longNonce } })).status).toBe(200);
  });

  it("drops idToken.user and every other extra field: the name and email Apple did not sign are not stored", async () => {
    mockApple();
    const response = await post("/api/auth/sign-in/social", {
      provider: "apple",
      idToken: { token: await idToken(), user: { name: { firstName: "Mallory", lastName: "Spoof" }, email: "mallory@example.com" }, expiresAt: 1 },
      name: "Mallory",
      email: "mallory@example.com",
      image: "https://evil.example/x.png",
    });
    expect(response.status).toBe(200);
    const users = await db().select().from(user).all();
    expect(users[0]!.name).toBe("");
    expect(users[0]!.image).toBeNull();
    expect(users[0]!.appleEmail).toBe(EMAIL);
    expect(JSON.stringify(users)).not.toContain("Mallory");
    expect(JSON.stringify(users)).not.toContain("mallory@");
  });

  it("stores at most 256 characters of the User-Agent", async () => {
    mockApple();
    const response = await app.request(
      `${BASE}/api/auth/sign-in/social`,
      { method: "POST", headers: { "content-type": "application/json", "user-agent": `Seasign/1 ${"x".repeat(60_000)}` }, body: JSON.stringify({ provider: "apple", idToken: { token: await idToken() } }) },
      testEnv(),
    );
    expect(response.status).toBe(200);
    const stored = (await db().select().from(session).all())[0]!.userAgent!;
    expect(stored.length).toBeLessThanOrEqual(256);
    expect(stored.startsWith("Seasign/1 ")).toBe(true);
  });
});

describe("requireSession", () => {
  async function signedIn() {
    mockApple();
    const response = await signIn(await idToken());
    expect(response.status).toBe(200);
    const body = (await response.json()) as { token: string; user: { id: string } };
    return { bearer: response.headers.get("set-auth-token")!, rawToken: body.token, userId: body.user.id };
  }

  it("passes the user ID of the bearer token's session to the route", async () => {
    const { bearer, userId } = await signedIn();
    const response = await askProbe({ authorization: `Bearer ${bearer}` });
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ userId });
  });

  it("refuses the bare session token from the sign-in body: only the signed set-auth-token value counts", async () => {
    const { rawToken, bearer } = await signedIn();
    expect(bearer.startsWith(`${rawToken}.`)).toBe(true);
    const response = await askProbe({ authorization: `Bearer ${rawToken}` });
    expect(response.status).toBe(401);
    expect(await response.json()).toEqual(UNAUTHORIZED);
  });

  it("answers 401 without an Authorization header", async () => {
    const response = await askProbe();
    expect(response.status).toBe(401);
    expect(await response.json()).toEqual(UNAUTHORIZED);
  });

  it("answers 401 for a token that is not a session", async () => {
    await signedIn();
    for (const value of ["Bearer not-a-session", "Bearer ", "Basic dXNlcjpwYXNz", "Bearer a.b", "bearer x.y.z"]) {
      const response = await askProbe({ authorization: value });
      expect(response.status, value).toBe(401);
      expect(await response.json()).toEqual(UNAUTHORIZED);
    }
  });

  it("answers 401 for a session token with a forged signature", async () => {
    const { bearer } = await signedIn();
    const [token] = bearer.split(".");
    const response = await askProbe({ authorization: `Bearer ${token}.${"A".repeat(43)}` });
    expect(response.status).toBe(401);
  });

  it("answers 401 for a session that has expired", async () => {
    const { bearer, userId } = await signedIn();
    await db().update(session).set({ expiresAt: new Date(Date.now() - 60_000) }).where(eq(session.userId, userId));
    const response = await askProbe({ authorization: `Bearer ${bearer}` });
    expect(response.status).toBe(401);
  });

  it("answers 401 for a session that was deleted on the server", async () => {
    const { bearer, userId } = await signedIn();
    await db().delete(session).where(eq(session.userId, userId));
    const response = await askProbe({ authorization: `Bearer ${bearer}` });
    expect(response.status).toBe(401);
  });

  it("answers 401 after the phone signs out with its bearer token", async () => {
    const { bearer } = await signedIn();
    const out = await app.request(`${BASE}/api/auth/sign-out`, { method: "POST", headers: { authorization: `Bearer ${bearer}` } }, testEnv());
    expect(out.status).toBe(200);
    expect(await db().select().from(session).all()).toHaveLength(0);
    const response = await askProbe({ authorization: `Bearer ${bearer}` });
    expect(response.status).toBe(401);
  });

  it("does not accept the session as a cookie: only the Authorization header counts", async () => {
    const { bearer } = await signedIn();
    for (const name of ["better-auth.session_token", "__Secure-better-auth.session_token"]) {
      const response = await askProbe({ cookie: `${name}=${encodeURIComponent(bearer)}` });
      expect(response.status, name).toBe(401);
    }
  });

  it("answers 503 when the auth secret is not set", async () => {
    const { bearer } = await signedIn();
    const response = await askProbe({ authorization: `Bearer ${bearer}` }, testEnv({ BETTER_AUTH_SECRET: undefined }));
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual(AUTH_UNAVAILABLE);
  });

  it("says Cache-Control: no-store on every refusal, even on a route with no cache middleware of its own", async () => {
    const { bearer, userId } = await signedIn();
    const refusals = [
      await askProbe(),
      await askProbe({ authorization: "Bearer not-a-session" }),
      await askProbe({ authorization: `Bearer ${bearer}` }, testEnv({ BETTER_AUTH_SECRET: undefined })),
    ];
    await db().delete(session).where(eq(session.userId, userId));
    refusals.push(await askProbe({ authorization: `Bearer ${bearer}` }));
    expect(refusals.map((answer) => answer.status)).toEqual([401, 401, 503, 401]);
    for (const answer of refusals) expect(answer.headers.get("cache-control"), String(answer.status)).toBe("no-store");
  });
});

describe("session length: 90 days, renewed on use (the user's choice, 2026-11-27)", () => {
  const DAY = 24 * 60 * 60 * 1000;
  const NINETY_DAYS = 90 * DAY;

  async function signedIn() {
    mockApple();
    const response = await signIn(await idToken());
    expect(response.status).toBe(200);
    return { bearer: response.headers.get("set-auth-token")!, userId: ((await response.json()) as { user: { id: string } }).user.id };
  }
  const expiresAt = async (userId: string) => (await db().select().from(session).where(eq(session.userId, userId)).get())!.expiresAt.getTime();
  const setExpiry = (userId: string, at: number) => db().update(session).set({ expiresAt: new Date(at) }).where(eq(session.userId, userId));
  /** Expects a time within a minute of `expected`. */
  const near = (actual: number, expected: number) => expect(Math.abs(actual - expected)).toBeLessThan(60_000);

  it("is configured as 90 days, renewed at most once a day", () => {
    expect(SESSION_EXPIRES_IN).toBe(90 * 24 * 60 * 60);
    expect(SESSION_UPDATE_AGE).toBe(24 * 60 * 60);
    expect(createAuth(testEnv())!.options.session).toMatchObject({ expiresIn: SESSION_EXPIRES_IN, updateAge: SESSION_UPDATE_AGE });
  });

  it("a new session ends 90 days after sign-in", async () => {
    const { userId } = await signedIn();
    near(await expiresAt(userId), Date.now() + NINETY_DAYS);
  });

  it("a use through requireSession after more than a day moves the end to 90 days from now, with the same bearer token", async () => {
    const { bearer, userId } = await signedIn();
    // As if last renewed ten days ago.
    await setExpiry(userId, Date.now() + 80 * DAY);
    const response = await askProbe({ authorization: `Bearer ${bearer}` });
    expect(response.status).toBe(200);
    near(await expiresAt(userId), Date.now() + NINETY_DAYS);
    // The phone's token still works after the renewal.
    expect((await askProbe({ authorization: `Bearer ${bearer}` })).status).toBe(200);
  });

  it("a use through GET /api/auth/get-session renews it the same way", async () => {
    const { bearer, userId } = await signedIn();
    await setExpiry(userId, Date.now() + 80 * DAY);
    const response = await app.request(`${BASE}/api/auth/get-session`, { headers: { authorization: `Bearer ${bearer}` } }, testEnv());
    expect(response.status).toBe(200);
    near(await expiresAt(userId), Date.now() + NINETY_DAYS);
  });

  it("a use within a day of the last renewal leaves the end where it is (no D1 write on every request)", async () => {
    const { bearer, userId } = await signedIn();
    const endIfRenewedTwelveHoursAgo = Date.now() + NINETY_DAYS - DAY / 2;
    await setExpiry(userId, endIfRenewedTwelveHoursAgo);
    expect((await askProbe({ authorization: `Bearer ${bearer}` })).status).toBe(200);
    expect(await expiresAt(userId)).toBe(endIfRenewedTwelveHoursAgo);
  });

  it("a session unused for 90 days is over: 401, and the phone signs in again", async () => {
    const { bearer, userId } = await signedIn();
    await setExpiry(userId, Date.now() - 1000);
    expect((await askProbe({ authorization: `Bearer ${bearer}` })).status).toBe(401);
  });
});

describe("configuration locks (task 226)", () => {
  it("account linking is off in the built instance", () => {
    // Not observable by behaviour alone: with Better Auth emails made from the
    // sub nothing matches another account, and email_verified is false.
    expect(createAuth(testEnv())!.options.account?.accountLinking?.enabled).toBe(false);
  });

  it("a BETTER_AUTH_SECRETS binding, which would replace the checked secret, turns accounts off with 503", async () => {
    mockApple();
    captureConsole();
    const rotating = testEnv({ BETTER_AUTH_SECRETS: `1:${"s".repeat(40)}` });
    expect(createAuth(rotating)).toBeNull();
    const before = await rowCounts();
    const response = await signIn(await idToken(), rotating);
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual(AUTH_UNAVAILABLE);
    expect(await rowCounts()).toEqual(before);
    expect((await askProbe({ authorization: "Bearer x.y" }, rotating)).status).toBe(503);
  });
});

describe("each identity token signs in once (task 226)", () => {
  const sessions = async () => (await db().select().from(session).all()).length;

  it("a second sign-in with the same token is 401 token_used, hands out no session and leaves none behind", async () => {
    mockApple();
    const token = await idToken();
    const first = await signIn(token);
    expect(first.status).toBe(200);
    const before = await rowCounts();
    const again = await signIn(token);
    expect(again.status).toBe(401);
    expect(await again.json()).toEqual(AUTH_TOKEN_USED);
    expect(again.headers.get("set-auth-token")).toBeNull();
    expect(again.headers.get("cache-control")).toBe("no-store");
    expect(await rowCounts()).toEqual(before);
    // The first sign-in's session still works, and a new token signs in.
    expect((await askProbe({ authorization: `Bearer ${first.headers.get("set-auth-token")!}` })).status).toBe(200);
    expect((await signIn(await idToken())).status).toBe(200);
  });

  it("another spelling of the same token's signature is a replay too: the mark is keyed on the signed part", async () => {
    mockApple();
    const token = await idToken();
    expect((await signIn(token)).status).toBe(200);
    const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    const last = token.at(-1)!;
    const variants = [`${token.slice(0, -1)}${alphabet[(alphabet.indexOf(last) + 1) % 64]}`, `${token}=`, `${token}==`, `${token} `, `${token}.`];
    for (const variant of variants) {
      const answer = await signIn(variant);
      expect(answer.status, JSON.stringify(variant.slice(-3))).not.toBe(200);
      expect(answer.headers.get("set-auth-token")).toBeNull();
    }
    expect(await sessions()).toBe(1);
  });

  it("a token used at the same moment by several requests wins once", async () => {
    mockApple();
    // A returning user, so the first-sign-in race (tested above) is not in play.
    expect((await signIn(await idToken())).status).toBe(200);
    const token = await idToken();
    const answers = await Promise.all([1, 2, 3].map(() => signIn(token)));
    expect(answers.map((answer) => answer.status).sort()).toEqual([200, 401, 401]);
    expect(await sessions()).toBe(2);
  });

  it("a sign-in refused for another reason does not use the token up: the retry works", async () => {
    mockApple();
    const raw = "n-0S6_WzA2Mj";
    const token = await idToken(claims({ nonce: raw }));
    expect((await signIn(token, testEnv(), { nonce: "a-different-nonce" })).status).toBe(401);
    expect((await signIn(token, testEnv(), { nonce: raw })).status).toBe(200);
  });

  it("when the token cannot be recorded (D1 error) the sign-in is 500 with no session, and the same token works next time", async () => {
    mockApple();
    const lines = captureConsole();
    const token = await idToken();
    const failed = await signIn(token, testEnv({ DB: dbFailing(/INSERT INTO verification/i) }));
    expect(failed.status).toBe(500);
    expect(await failed.json()).toEqual(AUTH_SIGN_IN_FAILED);
    expect(failed.headers.get("set-auth-token")).toBeNull();
    expect(await sessions()).toBe(0);
    expect(lines.join("\n")).toContain("auth: could not record a used identity token; sign-in refused");
    expect(lines.join("\n")).not.toContain(token);
    expect((await signIn(token)).status).toBe(200);
  });

  it("remembers a used token for longer than Better Auth accepts it, keyed by its hash, and clears expired marks only", async () => {
    expect(USED_TOKEN_MEMORY_MS).toBeGreaterThan((60 * 60 + 60) * 1000);
    mockApple();
    const now = Date.now();
    await db().insert(verification).values([
      { id: `${USED_TOKEN_IDENTIFIER}:old`, identifier: USED_TOKEN_IDENTIFIER, value: "", expiresAt: new Date(now - 1000) },
      { id: "someone-else", identifier: "other", value: "x", expiresAt: new Date(now - 1000) },
    ]);
    const token = await idToken();
    expect((await signIn(token)).status).toBe(200);
    const rows = await db().select().from(verification).all();
    expect(rows.map((row) => row.id).sort()).toEqual([expect.stringMatching(new RegExp(`^${USED_TOKEN_IDENTIFIER}:[0-9a-f]{64}$`)), "someone-else"].sort());
    const mark = rows.find((row) => row.identifier === USED_TOKEN_IDENTIFIER)!;
    expect(JSON.stringify(mark)).not.toContain(token.split(".")[2]!);
    expect(Math.abs(mark.expiresAt.getTime() - (now + USED_TOKEN_MEMORY_MS))).toBeLessThan(60_000);
  });
});

describe("each identity token signs in once: checked before Better Auth runs (task 226 rework)", () => {
  it("a replay after the user was deleted is 401 token_used and makes no user, account or session again", async () => {
    const apple = mockApple();
    const token = await idToken();
    expect((await signIn(token)).status).toBe(200);
    // As account deletion will do (tasks 223, 225): the user and everything that cascades from it.
    await db().delete(user);
    expect(await db().select().from(account).all()).toHaveLength(0);
    const fetchesBefore = apple.keyFetches();
    const before = await rowCounts();
    const again = await signIn(token);
    expect(again.status).toBe(401);
    expect(await again.json()).toEqual(AUTH_TOKEN_USED);
    expect(await rowCounts()).toEqual(before);
    expect(before.user).toBe(0);
    expect(before.account).toBe(0);
    expect(before.session).toBe(0);
    // Better Auth never ran: Apple's key list was not even fetched.
    expect(apple.keyFetches()).toBe(fetchesBefore);
  });

  it("a D1 error on that check lets the sign-in go on (the insert after Better Auth still makes the token single-use)", async () => {
    mockApple();
    const lines = captureConsole();
    const token = await idToken();
    const served = await signIn(token, testEnv({ DB: dbFailing(/SELECT 1 FROM verification/i) }));
    expect(served.status).toBe(200);
    expect(lines.join("\n")).toContain("auth: could not check for a used identity token; sign-in goes on");
    expect(lines.join("\n")).not.toContain(token);
    // A replay while the check still fails is refused by the insert, with its session removed.
    const again = await signIn(token, testEnv({ DB: dbFailing(/SELECT 1 FROM verification/i) }));
    expect(again.status).toBe(401);
    expect(await again.json()).toEqual(AUTH_TOKEN_USED);
    expect(await db().select().from(session).all()).toHaveLength(1);
  });
});

describe("a replay that gets past the broken check leaves no account behind (task 234)", () => {
  const USED_CHECK = /SELECT 1 FROM verification/i;
  const SESSION_INSERT = /insert into "session"/i;
  const userIdOf = async (response: Response) => ((await response.json()) as { user: { id: string } }).user.id;
  /** What the session route says about this sign-in's bearer token. */
  const probeAs = async (signedIn: Response) => (await askProbe({ authorization: `Bearer ${signedIn.headers.get("set-auth-token")!}` })).json();
  const counts = async () => {
    const all = await rowCounts();
    return { user: all.user, account: all.account, session: all.session };
  };

  it("after the account was deleted, a replay while the check fails is 401 token_used and leaves no user, account or session", async () => {
    mockApple();
    const lines = captureConsole();
    const token = await idToken();
    expect((await signIn(token)).status).toBe(200);
    // As DELETE /v1/account does: the user and everything that cascades from it; the mark stays.
    await db().delete(user);
    expect(await counts()).toEqual({ user: 0, account: 0, session: 0 });

    const replay = await signIn(token, testEnv({ DB: dbFailing(USED_CHECK) }));
    expect(replay.status).toBe(401);
    expect(await replay.json()).toEqual(AUTH_TOKEN_USED);
    expect(replay.headers.get("set-auth-token")).toBeNull();
    expect(lines.join("\n")).toContain("auth: could not check for a used identity token; sign-in goes on");
    expect(await counts()).toEqual({ user: 0, account: 0, session: 0 });
    expect(await env.DB.prepare("SELECT count(*) AS n FROM user WHERE email = ?1").bind(accountEmail(SUB)).first<{ n: number }>()).toEqual({ n: 0 });

    // A fresh token is a new, whole account.
    const fresh = await signIn(await idToken());
    expect(fresh.status).toBe(200);
    expect(await counts()).toEqual({ user: 1, account: 1, session: 1 });
  });

  it("never removes an account that existed before the request, even one with no session and no data left", async () => {
    mockApple();
    const token = await idToken();
    const first = await signIn(token);
    const id = await userIdOf(first.clone());
    // Signed out everywhere: only "this request did not make it" protects the account now.
    await db().delete(session);
    const replay = await signIn(token, testEnv({ DB: dbFailing(USED_CHECK) }));
    expect(replay.status).toBe(401);
    expect((await db().select().from(user).all()).map((row) => row.id)).toEqual([id]);
    expect((await db().select().from(account).all()).map((row) => row.userId)).toEqual([id]);
    expect(await db().select().from(session).all()).toHaveLength(0);
    // And with a live session, the account and that session stay too.
    const live = await signIn(await idToken());
    expect(await userIdOf(live.clone())).toBe(id);
    expect((await signIn(token, testEnv({ DB: dbFailing(USED_CHECK) }))).status).toBe(401);
    expect(await probeAs(live)).toEqual({ userId: id });
  });

  it("keeps the user it made when the same token, used at the same moment, has signed in to it", async () => {
    mockApple();
    const token = await idToken();
    let winner: Response | undefined;
    // This request makes the user and account; in the gap after its session insert the same token signs in again and wins the mark.
    const loser = await signIn(
      token,
      testEnv({
        DB: dbPausingAfter(SESSION_INSERT, async () => {
          winner = await signIn(token);
        }),
      }),
    );
    expect(winner!.status).toBe(200);
    expect(loser.status).toBe(401);
    expect(await loser.json()).toEqual(AUTH_TOKEN_USED);
    const id = await userIdOf(winner!.clone());
    expect((await db().select().from(user).all()).map((row) => row.id)).toEqual([id]);
    expect((await db().select().from(account).all()).map((row) => row.userId)).toEqual([id]);
    expect((await db().select().from(session).all()).map((row) => row.userId)).toEqual([id]);
    expect(await probeAs(winner!)).toEqual({ userId: id });
  });

  it("keeps the user it made when a legitimate first sign-in with another token for the same Apple ID has signed in to it", async () => {
    mockApple();
    const used = await idToken();
    expect((await signIn(used)).status).toBe(200);
    await db().delete(user);
    let legitimate: Response | undefined;
    const replay = await signIn(
      used,
      testEnv({
        DB: dbPausingAfter(
          SESSION_INSERT,
          async () => {
            legitimate = await signIn(await idToken());
          },
          dbFailing(USED_CHECK),
        ),
      }),
    );
    expect(legitimate!.status).toBe(200);
    expect(replay.status).toBe(401);
    expect(await replay.json()).toEqual(AUTH_TOKEN_USED);
    const id = await userIdOf(legitimate!.clone());
    expect((await db().select().from(user).all()).map((row) => row.id)).toEqual([id]);
    expect((await db().select().from(account).all()).map((row) => row.userId)).toEqual([id]);
    expect((await db().select().from(session).all()).map((row) => row.userId)).toEqual([id]);
    expect(await probeAs(legitimate!)).toEqual({ userId: id });
  });

  it("when the removal fails, the user and its account stay together and only the session goes; the next sign-in uses them", async () => {
    mockApple();
    const lines = captureConsole();
    const token = await idToken();
    expect((await signIn(token)).status).toBe(200);
    await db().delete(user);
    const replay = await signIn(token, testEnv({ DB: dbFailing(/SELECT 1 FROM verification|DELETE FROM user WHERE id/, 2) }));
    expect(replay.status).toBe(401);
    expect(lines.join("\n")).toContain("auth: could not remove the account a refused sign-in made");
    const users = await db().select().from(user).all();
    expect(users).toHaveLength(1);
    expect((await db().select().from(account).all()).map((row) => row.userId)).toEqual([users[0]!.id]);
    expect(await db().select().from(session).all()).toHaveLength(0);
    const next = await signIn(await idToken());
    expect(next.status).toBe(200);
    expect(await userIdOf(next)).toBe(users[0]!.id);
  });
});

describe("requireSession when reading the session throws (task 226 rework)", () => {
  async function signedIn() {
    mockApple();
    const response = await signIn(await idToken());
    expect(response.status).toBe(200);
    const body = (await response.json()) as { token: string; user: { id: string } };
    return { bearer: response.headers.get("set-auth-token")!, rawToken: body.token, userId: body.user.id };
  }

  it("a D1 error on the session read is 503 auth_unavailable with no-store, and prints neither token", async () => {
    const { bearer, rawToken } = await signedIn();
    const lines = captureConsole();
    const response = await askProbe({ authorization: `Bearer ${bearer}` }, testEnv({ DB: dbFailingOnRun(/from "session"/i) }));
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual(SESSION_UNAVAILABLE);
    expect(response.headers.get("cache-control")).toBe("no-store");
    const printed = lines.join("\n");
    expect(printed).toContain("auth: could not read the session; answered 503");
    expect(printed).not.toContain(rawToken);
    expect(printed).not.toContain(bearer);
  });

  it("a D1 error on the daily renewal is 503 the same way, printing neither token", async () => {
    const { bearer, rawToken, userId } = await signedIn();
    await db().update(session).set({ expiresAt: new Date(Date.now() + 80 * 24 * 60 * 60 * 1000) }).where(eq(session.userId, userId));
    const lines = captureConsole();
    const response = await askProbe({ authorization: `Bearer ${bearer}` }, testEnv({ DB: dbFailingOnRun(/update "session"/i) }));
    expect(response.status).toBe(503);
    expect(response.headers.get("cache-control")).toBe("no-store");
    const printed = lines.join("\n");
    expect(printed).not.toContain(rawToken);
    expect(printed).not.toContain(bearer);
  });

  it("a session deleted while its renewal runs (a sign-out racing the request) is 401 with no-store", async () => {
    const { bearer, rawToken, userId } = await signedIn();
    await db().update(session).set({ expiresAt: new Date(Date.now() + 80 * 24 * 60 * 60 * 1000) }).where(eq(session.userId, userId));
    const lines = captureConsole();
    const racing = dbPausingAfter(/from "session"/i, async () => {
      await env.DB.prepare("DELETE FROM session").run();
    });
    const response = await askProbe({ authorization: `Bearer ${bearer}` }, testEnv({ DB: racing }));
    expect(response.status).toBe(401);
    expect(await response.json()).toEqual(UNAUTHORIZED);
    expect(response.headers.get("cache-control")).toBe("no-store");
    expect(lines.join("\n")).not.toContain(rawToken);
  });
});

describe("Better Auth's own endpoints when D1 fails (task 226 rework)", () => {
  it("get-session and sign-out print neither the bearer nor the bare session token", async () => {
    mockApple();
    const signed = await signIn(await idToken());
    const bearer = signed.headers.get("set-auth-token")!;
    const rawToken = ((await signed.json()) as { token: string }).token;
    const lines = captureConsole();
    const failing = testEnv({ DB: dbFailingOnRun(/"session"/i) });
    const read = await app.request(`${BASE}/api/auth/get-session`, { headers: { authorization: `Bearer ${bearer}` } }, failing);
    const out = await app.request(`${BASE}/api/auth/sign-out`, { method: "POST", headers: { authorization: `Bearer ${bearer}` } }, failing);
    // Task 236: the fixed 503 requireSession gives too, not Better Auth's own 500.
    expect(read.status).toBe(503);
    expect(await read.clone().json()).toEqual(SESSION_UNAVAILABLE);
    // Better Auth answers a sign-out whose delete failed as a success; the
    // session row stays until it expires, though the phone drops its token.
    expect(out.status).toBe(200);
    for (const answer of [read, out]) {
      const text = await answer.text();
      expect(text).not.toContain(rawToken);
      expect(answer.headers.get("cache-control")).toBe("no-store");
    }
    const printed = lines.join("\n");
    expect(printed).not.toContain(rawToken);
    expect(printed).not.toContain(bearer);
  });
});

/**
 * env.DB, recording every string bound to a statement, and, when `failAt` is
 * given, failing the `failAt`-th call that runs SQL (a statement's run, all,
 * first or raw, or one batch) as a real D1 error does: when it runs, so
 * Drizzle wraps it in an error listing the query's parameters (task 236).
 */
function dbFailingAtStep(failAt?: number) {
  const bound: string[] = [];
  let steps = 0;
  const unwrap = new WeakMap<object, D1PreparedStatement>();
  const step = () => ++steps === failAt;
  const failure = () => Promise.reject(new Error("D1_ERROR: failed (test)"));
  const wrap = (statement: D1PreparedStatement): D1PreparedStatement => {
    const proxy = new Proxy(statement, {
      get(target, prop) {
        if (prop === "bind")
          return (...values: unknown[]) => {
            for (const value of values) if (typeof value === "string") bound.push(value);
            return wrap(target.bind(...values));
          };
        if (prop === "run" || prop === "all" || prop === "first" || prop === "raw")
          return (...args: unknown[]) => (step() ? failure() : (target[prop] as (...a: unknown[]) => Promise<unknown>).apply(target, args));
        const value = Reflect.get(target, prop);
        return typeof value === "function" ? value.bind(target) : value;
      },
    });
    unwrap.set(proxy, statement);
    return proxy;
  };
  const db = new Proxy(env.DB, {
    get(target, prop) {
      if (prop === "prepare") return (sql: string) => wrap(target.prepare(sql));
      if (prop === "batch") return (statements: D1PreparedStatement[]) => (step() ? failure() : target.batch(statements.map((s) => unwrap.get(s) ?? s)));
      const value = Reflect.get(target, prop);
      return typeof value === "function" ? value.bind(target) : value;
    },
  });
  return { db, bound, steps: () => steps };
}

describe("a failure inside Better Auth prints nothing of the request (task 236)", () => {
  const USER_AGENT = "Seasign/1 CFNetwork";
  /** Ends captureConsole's spies (and the fetch stub, made again), so the next step captures afresh. */
  const releaseConsole = () => {
    vi.restoreAllMocks();
    mockApple();
  };

  /** Every value that must never be printed: what was bound to any statement (long enough to be data), the tokens, the User-Agent, the user IDs. */
  async function secretsOf(extra: string[], bound: string[]): Promise<string[]> {
    const ids = (await db().select().from(user).all()).map((row) => row.id);
    const sessions = (await db().select().from(session).all()).map((row) => row.token);
    return [...new Set([...extra, ...ids, ...sessions, ...bound.filter((value) => value.length >= 12 && value !== USED_TOKEN_IDENTIFIER), USER_AGENT])];
  }

  function expectNothingPrinted(lines: string[], secrets: string[], label: string) {
    const printed = lines.join("\n");
    for (const secret of secrets) expect(printed.includes(secret), `${label}: printed ${secret.slice(0, 12)}…`).toBe(false);
  }

  it("a sign-in whose session insert fails is the fixed 500, prints no token, user ID or User-Agent, and its token works on the retry", async () => {
    mockApple();
    const lines = captureConsole();
    const token = await idToken();
    const failing = dbFailingOnRun(/insert into "session"/i);
    const failed = await signIn(token, testEnv({ DB: failing }));
    expect(failed.status).toBe(500);
    expect(await failed.json()).toEqual(AUTH_SIGN_IN_FAILED);
    expect(failed.headers.get("set-auth-token")).toBeNull();
    expect(failed.headers.get("cache-control")).toBe("no-store");
    const [made] = await db().select().from(user).all();
    expect(made).toBeDefined();
    expect(lines.join("\n")).toContain("auth: sign-in failed inside Better Auth");
    expect(lines.join("\n")).not.toContain("# SERVER_ERROR");
    expectNothingPrinted(lines, [token, made!.id, made!.email, USER_AGENT], "session insert");
    // The token was not used up: the retry signs in to the user and account the failed one made.
    const retry = await signIn(token);
    expect(retry.status).toBe(200);
    expect(((await retry.json()) as { user: { id: string } }).user.id).toBe(made!.id);
  });

  it("sign-in, first and returning: D1 failing at each step prints nothing of the request, and every 500 has the fixed body and leaves the token usable", async () => {
    for (const returning of [false, true]) {
      mockApple();
      // How many steps an ordinary sign-in of this kind takes.
      const sub = (n: number) => `00${returning ? 9 : 8}236.${n.toString(16).padStart(32, "0")}.0236`;
      if (returning) expect((await signIn(await idToken(claims({ sub: sub(0) })))).status).toBe(200);
      const baseline = dbFailingAtStep();
      expect((await signIn(await idToken(claims({ sub: returning ? sub(0) : sub(1000) })), testEnv({ DB: baseline.db }))).status).toBe(200);
      const total = baseline.steps();
      expect(total).toBeGreaterThan(3);
      for (let n = 1; n <= total; n++) {
        const theSub = returning ? sub(0) : sub(n);
        const token = await idToken(claims({ sub: theSub }));
        const failing = dbFailingAtStep(n);
        const lines = captureConsole();
        const answer = await signIn(token, testEnv({ DB: failing.db }));
        const label = `${returning ? "returning" : "first"} sign-in, step ${n} of ${total}: ${answer.status}`;
        expect([200, 401, 500], label).toContain(answer.status);
        const text = await answer.clone().text();
        if (answer.status === 500) {
          expect(JSON.parse(text), label).toEqual(AUTH_SIGN_IN_FAILED);
          expect(answer.headers.get("set-auth-token"), label).toBeNull();
        }
        const rawToken = answer.status === 200 ? ((await answer.json()) as { token: string }).token : "";
        const bearer = answer.headers.get("set-auth-token") ?? "";
        const secrets = await secretsOf([token, ...(rawToken ? [rawToken] : []), ...(bearer ? [bearer] : [])], failing.bound);
        expectNothingPrinted(lines, secrets, label);
        expect(lines.join("\n"), label).not.toContain("# SERVER_ERROR");
        if (answer.status === 500) expect((await signIn(token)).status, `${label}: the retry`).toBe(200);
        releaseConsole();
      }
      vi.restoreAllMocks();
    }
  });

  it("get-session and sign-out: D1 failing at each step prints nothing of the request and answers only fixed bodies", async () => {
    mockApple();
    for (const path of ["/api/auth/get-session", "/api/auth/sign-out"] as const) {
      const call = async (bearer: string, bindings: CloudflareBindings) =>
        app.request(`${BASE}${path}`, { method: path.endsWith("sign-out") ? "POST" : "GET", headers: { authorization: `Bearer ${bearer}`, "user-agent": USER_AGENT } }, bindings);
      const baselineSession = await signIn(await idToken());
      const baseline = dbFailingAtStep();
      expect((await call(baselineSession.headers.get("set-auth-token")!, testEnv({ DB: baseline.db }))).status).toBe(200);
      const total = baseline.steps();
      expect(total).toBeGreaterThan(0);
      const statuses: number[] = [];
      for (let n = 1; n <= total; n++) {
        const signed = await signIn(await idToken());
        const bearer = signed.headers.get("set-auth-token")!;
        const rawToken = ((await signed.json()) as { token: string }).token;
        const failing = dbFailingAtStep(n);
        const lines = captureConsole();
        const answer = await call(bearer, testEnv({ DB: failing.db }));
        const label = `${path}, step ${n} of ${total}: ${answer.status}`;
        statuses.push(answer.status);
        // get-session: served, or the fixed 503. sign-out: Better Auth answers a failed delete as a success (task 226), or the fixed 500.
        expect(path.endsWith("sign-out") ? [200, 500] : [200, 503], label).toContain(answer.status);
        const text = await answer.text();
        if (answer.status >= 500) {
          expect(JSON.parse(text), label).toEqual(path.endsWith("sign-out") ? AUTH_SIGN_OUT_FAILED : SESSION_UNAVAILABLE);
          expect(answer.status, label).toBe(path.endsWith("sign-out") ? 500 : 503);
        }
        expect(text, label).not.toContain(rawToken);
        expectNothingPrinted(lines, await secretsOf([bearer, rawToken], failing.bound), label);
        expect(lines.join("\n"), label).not.toContain("# SERVER_ERROR");
        releaseConsole();
      }
      // A failed session read is reached at least once, and answered with the fixed 503.
      if (path.endsWith("get-session")) expect(statuses).toContain(503);
    }
  });

  it("a sign-in whose user is removed after Better Auth found it (a real foreign-key failure on the session insert) is the fixed 500, prints nothing, and the same token works next", async () => {
    mockApple();
    const first = await signIn(await idToken());
    const existing = ((await first.json()) as { user: { id: string } }).user.id;
    const lines = captureConsole();
    const token = await idToken();
    let removedInGap = false;
    const failed = await signIn(
      token,
      testEnv({
        // After Better Auth's last read of the user and before its session insert: as a refused replay's cleanup would.
        DB: dbPausingAfter(/^select .*from "user"/i, async () => {
          await db().delete(user);
          removedInGap = true;
        }),
      }),
    );
    expect(removedInGap).toBe(true);
    expect(failed.status).toBe(500);
    expect(await failed.json()).toEqual(AUTH_SIGN_IN_FAILED);
    expect(failed.headers.get("set-auth-token")).toBeNull();
    expect(lines.join("\n")).toContain("auth: sign-in failed inside Better Auth");
    expect(lines.join("\n")).not.toContain("# SERVER_ERROR");
    expectNothingPrinted(lines, [token, existing, accountEmail(SUB), SUB, USER_AGENT], "session foreign key");
    const counts = await rowCounts();
    expect({ user: counts.user, account: counts.account, session: counts.session }).toEqual({ user: 0, account: 0, session: 0 });
    // The token was not used up: the retry makes a new account.
    const retry = await signIn(token);
    expect(retry.status).toBe(200);
    expect(((await retry.json()) as { user: { id: string } }).user.id).not.toBe(existing);
  });
});

describe("the token_used cleanup keeps a user that holds data (task 236)", () => {
  it("a user this request made, with no session left but a row of data written in the gap, is not removed", async () => {
    mockApple();
    const used = await idToken();
    expect((await signIn(used)).status).toBe(200);
    await db().delete(user);
    // In the gap after the replay's session insert: someone signed in to the new user, wrote data, and signed out again.
    const replay = await signIn(
      used,
      testEnv({
        DB: dbPausingAfter(
          /insert into "session"/i,
          async () => {
            const [made] = await db().select().from(user).all();
            await env.DB.prepare("INSERT INTO sync_state (user_id, revision) VALUES (?1, 1)").bind(made!.id).run();
          },
          dbFailing(/SELECT 1 FROM verification/i),
        ),
      }),
    );
    expect(replay.status).toBe(401);
    expect(await replay.json()).toEqual(AUTH_TOKEN_USED);
    const users = await db().select().from(user).all();
    expect(users).toHaveLength(1);
    expect((await db().select().from(account).all()).map((row) => row.userId)).toEqual([users[0]!.id]);
    expect(await db().select().from(session).all()).toHaveLength(0);
    expect(await env.DB.prepare("SELECT count(*) AS n FROM sync_state WHERE user_id = ?1").bind(users[0]!.id).first<{ n: number }>()).toEqual({ n: 1 });
  });
});
