// POST /v1/apple/sign-in-notifications (task 232): Sign in with Apple
// server-to-server notifications. Real bearer sessions (test/apple-sign-in.ts),
// notices signed with an RSA key made here, and Apple's key list answered by a
// stubbed fetch that records every call. Nothing leaves the test.
import { env } from "cloudflare:workers";
import { afterEach, beforeAll, beforeEach, describe, expect, it, vi } from "vitest";
import { app } from "../src/app.ts";
import { APPLE_KEYS_URL, KEY_CACHE_MS, KEY_REFETCH_MIN_MS, appleKeysDeadline, resetAppleKeyCache } from "../src/lib/apple-sign-in-notice.ts";
import { RATE_LIMITS } from "../src/lib/rate-limit.ts";
import { APPLE_SIGN_IN_NOTIFICATIONS_PATH } from "../src/routes/apple-sign-in-notifications.ts";
import { signInAs } from "./apple-sign-in.ts";
import { BASE, BUNDLE_ID, insertRow, setUpWorld } from "./discover-world.ts";

setUpWorld();

const KID = "NOTICEK232";
const RSA = { name: "RSASSA-PKCS1-v1_5", modulusLength: 2048, publicExponent: new Uint8Array([1, 0, 1]), hash: "SHA-256" };

const bytesToBase64url = (bytes: ArrayBuffer | Uint8Array) =>
  btoa(String.fromCharCode(...new Uint8Array(bytes)))
    .replace(/\+/g, "-")
    .replace(/\//g, "_")
    .replace(/=+$/, "");
const jsonToBase64url = (value: unknown) => bytesToBase64url(new TextEncoder().encode(JSON.stringify(value)));

let applePrivate: CryptoKey;
let appleJwk: Record<string, unknown>;
let otherPrivate: CryptoKey;

beforeAll(async () => {
  const pair = (await crypto.subtle.generateKey(RSA, true, ["sign", "verify"])) as CryptoKeyPair;
  const jwk = (await crypto.subtle.exportKey("jwk", pair.publicKey)) as JsonWebKey;
  applePrivate = pair.privateKey;
  appleJwk = { kty: "RSA", kid: KID, use: "sig", alg: "RS256", n: jwk.n, e: jwk.e };
  otherPrivate = ((await crypto.subtle.generateKey(RSA, true, ["sign", "verify"])) as CryptoKeyPair).privateKey;
});

beforeEach(() => resetAppleKeyCache());
afterEach(() => {
  vi.restoreAllMocks();
  appleKeysDeadline.ms = 5000;
});

let subSerial = 0;
const nextSub = () => `001232.${(++subSerial).toString(16).padStart(8, "0")}.0232`;
const nowSeconds = () => Math.floor(Date.now() / 1000);

type NoticeOptions = {
  claims?: Record<string, unknown>;
  header?: Record<string, unknown>;
  key?: CryptoKey;
  eventsAsString?: boolean;
};

/** A notice as Apple shapes it: `{payload: <JWT>}`, signed RS256. */
async function notice(type: string, sub: string | undefined, options: NoticeOptions = {}): Promise<string> {
  const events: Record<string, unknown> = { type, event_time: Date.now() };
  if (sub !== undefined) events.sub = sub;
  const claims = {
    iss: "https://appleid.apple.com",
    aud: BUNDLE_ID,
    iat: nowSeconds(),
    jti: crypto.randomUUID(),
    events: options.eventsAsString === false ? events : JSON.stringify(events),
    ...options.claims,
  };
  const input = `${jsonToBase64url({ alg: "RS256", kid: KID, ...options.header })}.${jsonToBase64url(claims)}`;
  const signature = await crypto.subtle.sign("RSASSA-PKCS1-v1_5", options.key ?? applePrivate, new TextEncoder().encode(input));
  return JSON.stringify({ payload: `${input}.${bytesToBase64url(signature)}` });
}

type KeysAnswer = "ok" | "fail" | "throw" | (() => Response);

/** POSTs `body` to the endpoint with Apple's key list stubbed; returns the answer and every URL fetched. */
async function post(body: string, keys: KeysAnswer = "ok", envBindings: CloudflareBindings = env as unknown as CloudflareBindings, headers: Record<string, string> = {}) {
  const fetched: string[] = [];
  const spy = vi.spyOn(globalThis, "fetch").mockImplementation(async (url, init) => {
    const request = new Request(url, init);
    fetched.push(request.url);
    if (request.url !== APPLE_KEYS_URL) return new Response("unexpected", { status: 500 });
    if (keys === "throw") throw new Error("no network");
    if (keys === "fail") return new Response("busy", { status: 503 });
    if (typeof keys === "function") return keys();
    return new Response(JSON.stringify({ keys: [appleJwk] }), { status: 200, headers: { "content-type": "application/json" } });
  });
  try {
    const response = await app.request(
      `${BASE}${APPLE_SIGN_IN_NOTIFICATIONS_PATH}`,
      { method: "POST", headers: { "content-type": "application/json", ...headers }, body },
      envBindings,
    );
    return { response, fetched };
  } finally {
    spy.mockRestore();
  }
}

const getSession = async (bearer: string) => {
  const response = await app.request(`${BASE}/api/auth/get-session`, { headers: { authorization: `Bearer ${bearer}` } }, env as unknown as CloudflareBindings);
  return (await response.json()) as { user: { id: string } } | null;
};
/** A route behind requireSession: 401 only when the session is gone (a live one gets past it). */
const syncStatus = async (bearer: string) =>
  (await app.request(`${BASE}/v1/sync/settings`, { headers: { authorization: `Bearer ${bearer}` } }, env as unknown as CloudflareBindings)).status;

const sessionCount = async (userId: string) => (await env.DB.prepare("SELECT COUNT(*) AS n FROM session WHERE user_id = ?1").bind(userId).first<{ n: number }>())!.n;

/** Moves a session's creation time back, found by its bearer's token part. */
const backdate = (bearer: string, ms: number) => env.DB.prepare("UPDATE session SET created_at = created_at - ?1 WHERE token = ?2").bind(ms, bearer.split(".")[0]).run();

function captureConsole() {
  const spies = (["log", "info", "warn", "error", "debug"] as const).map((method) => vi.spyOn(console, method).mockImplementation(() => {}));
  return { text: () => spies.flatMap((spy) => spy.mock.calls.flat()).map(String).join("\n") };
}

describe("a verified consent-revoked or account-deleted notice", () => {
  for (const type of ["consent-revoked", "account-deleted"]) {
    it(`${type}: ends every session of that person; account and data (an old entitlement row included) stay; others untouched`, async () => {
      const sub = nextSub();
      const phone = await signInAs(sub);
      const secondPhone = await signInAs(sub);
      const other = await signInAs(nextSub());
      expect(secondPhone.userId).toBe(phone.userId);
      const row = await insertRow(phone.userId);
      await env.DB.prepare("INSERT INTO sync_state (user_id, revision) VALUES (?1, 4)").bind(phone.userId).run();
      expect(await sessionCount(phone.userId)).toBe(2);
      const logs = captureConsole();

      const { response, fetched } = await post(await notice(type, sub));
      expect(response.status).toBe(200);
      expect(await response.json()).toEqual({ received: true });
      expect(response.headers.get("cache-control")).toBe("no-store");
      expect(fetched).toEqual([APPLE_KEYS_URL]);

      expect(await sessionCount(phone.userId)).toBe(0);
      for (const bearer of [phone.bearer, secondPhone.bearer]) {
        expect(await getSession(bearer)).toBeNull();
        expect(await syncStatus(bearer)).toBe(401);
      }
      // The other person is still signed in.
      expect((await getSession(other.bearer))?.user.id).toBe(other.userId);
      expect(await syncStatus(other.bearer)).not.toBe(401);
      // Account, user, synced data and any old entitlement row stay.
      expect(await env.DB.prepare("SELECT id FROM user WHERE id = ?1").bind(phone.userId).first()).not.toBeNull();
      expect(await env.DB.prepare("SELECT account_id FROM account WHERE user_id = ?1").bind(phone.userId).first("account_id")).toBe(sub);
      expect(await env.DB.prepare("SELECT state FROM entitlements WHERE original_transaction_id = ?1").bind(row.originalTransactionId).first("state")).toBe("active");
      expect(await env.DB.prepare("SELECT revision FROM sync_state WHERE user_id = ?1").bind(phone.userId).first("revision")).toBe(4);
      // Nothing about the person is logged.
      expect(logs.text()).not.toContain(sub);
      expect(logs.text()).not.toContain(phone.userId);

      // Signing in again gives back the same account.
      const again = await signInAs(sub);
      expect(again.userId).toBe(phone.userId);
      expect((await getSession(again.bearer))?.user.id).toBe(phone.userId);
    });
  }

  it("reads `events` as an object as well as a JSON string", async () => {
    const sub = nextSub();
    const phone = await signInAs(sub);
    const { response } = await post(await notice("consent-revoked", sub, { eventsAsString: false }));
    expect(response.status).toBe(200);
    expect(await getSession(phone.bearer)).toBeNull();
  });

  it("ends a session made earlier in the notice's own second (iat is whole seconds)", async () => {
    const sub = nextSub();
    const phone = await signInAs(sub);
    // Same second or the one before: either way the session was made before the end of iat's second.
    const { response } = await post(await notice("consent-revoked", sub, { claims: { iat: nowSeconds() } }));
    expect(response.status).toBe(200);
    expect(await getSession(phone.bearer)).toBeNull();
  });

  it("a late or repeated notice spares a session made after it was issued", async () => {
    const sub = nextSub();
    const before = await signInAs(sub);
    await backdate(before.bearer, 120_000);
    const iat = nowSeconds() - 60;
    const after = await signInAs(sub);
    const body = await notice("consent-revoked", sub, { claims: { iat } });

    expect((await post(body)).response.status).toBe(200);
    expect(await getSession(before.bearer)).toBeNull();
    expect((await getSession(after.bearer))?.user.id).toBe(after.userId);
    // The same notice again (a replay): still only sessions from before it.
    expect((await post(body)).response.status).toBe(200);
    expect((await getSession(after.bearer))?.user.id).toBe(after.userId);
  });

  it("an iat in the future never reaches sessions made after now", async () => {
    const sub = nextSub();
    const phone = await signInAs(sub);
    const { response } = await post(await notice("account-deleted", sub, { claims: { iat: nowSeconds() + 3600 } }));
    expect(response.status).toBe(200);
    expect(await getSession(phone.bearer)).toBeNull();
    const again = await signInAs(sub);
    expect((await getSession(again.bearer))?.user.id).toBe(phone.userId);
  });

  it("a sub with no account gets the same answer, and nothing changes", async () => {
    const other = await signInAs(nextSub());
    const before = (await env.DB.prepare("SELECT COUNT(*) AS n FROM session").first<{ n: number }>())!.n;
    const { response } = await post(await notice("consent-revoked", "000000.ffffffffffffffffffffffffffffffff.0000"));
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ received: true });
    expect((await env.DB.prepare("SELECT COUNT(*) AS n FROM session").first<{ n: number }>())!.n).toBe(before);
    expect((await getSession(other.bearer))?.user.id).toBe(other.userId);
  });

  it("matches the sub exactly: another case is another Apple account", async () => {
    const sub = "001232.abcdef0123456789abcdef0123456789.0232";
    const phone = await signInAs(sub);
    expect((await post(await notice("consent-revoked", sub.toUpperCase()))).response.status).toBe(200);
    expect((await getSession(phone.bearer))?.user.id).toBe(phone.userId);
  });
});

describe("other verified notices", () => {
  for (const type of ["email-enabled", "email-disabled", "something-new"]) {
    it(`${type}: 200, and every session stays`, async () => {
      const sub = nextSub();
      const phone = await signInAs(sub);
      const { response } = await post(await notice(type, sub, { claims: { email: "x@privaterelay.appleid.com" } }));
      expect(response.status).toBe(200);
      expect(await response.json()).toEqual({ received: true });
      expect((await getSession(phone.bearer))?.user.id).toBe(phone.userId);
    });
  }
});

describe("anything not signed by Apple for this app", () => {
  const refuses = async (body: string, fetches: number) => {
    const { response, fetched } = await post(body);
    expect(response.status).toBe(400);
    expect(await response.json()).toEqual({ error: "invalid_notification", message: "Not a valid notification" });
    expect(response.headers.get("cache-control")).toBe("no-store");
    expect(fetched.length).toBe(fetches);
  };

  it("garbage bodies: refused with no fetch", async () => {
    for (const body of ["", "not json", "[]", "{}", JSON.stringify({ payload: 5 }), JSON.stringify({ payload: "a.b" }), JSON.stringify({ payload: "a.b.c" }), JSON.stringify({ signedPayload: "x.y.z" })]) {
      await refuses(body, 0);
    }
  });

  it("forgeries leave the sessions alone", async () => {
    const sub = nextSub();
    const phone = await signInAs(sub);
    const valid = JSON.parse(await notice("consent-revoked", sub)) as { payload: string };
    const [header, claims] = valid.payload.split(".") as [string, string, string];

    // alg none, with and without a signature part.
    const none = `${jsonToBase64url({ alg: "none", kid: KID })}.${claims}`;
    await refuses(JSON.stringify({ payload: `${none}.` }), 0);
    await refuses(JSON.stringify({ payload: `${none}.c2ln` }), 0);
    // HS256 keyed with Apple's public modulus (the classic key-confusion trick).
    const hsInput = `${jsonToBase64url({ alg: "HS256", kid: KID })}.${claims}`;
    const hmacKey = await crypto.subtle.importKey("raw", new TextEncoder().encode(JSON.stringify(appleJwk)), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
    const hs = bytesToBase64url(await crypto.subtle.sign("HMAC", hmacKey, new TextEncoder().encode(hsInput)));
    await refuses(JSON.stringify({ payload: `${hsInput}.${hs}` }), 0);
    // Wrong issuer or audience, a missing iat or sub: refused before the key list is read.
    await refuses(await notice("consent-revoked", sub, { claims: { iss: "https://appleid.example.com" } }), 0);
    await refuses(await notice("consent-revoked", sub, { claims: { aud: "com.example.other" } }), 0);
    await refuses(await notice("consent-revoked", sub, { claims: { aud: [BUNDLE_ID, "com.example.other"] } }), 0);
    await refuses(await notice("consent-revoked", sub, { claims: { iat: "now" } }), 0);
    await refuses(await notice("consent-revoked", undefined), 0);
    await refuses(await notice("consent-revoked", sub, { header: { crit: ["exp"] } }), 0);
    await refuses(await notice("consent-revoked", sub, { claims: { exp: nowSeconds() - 10 } }), 0);
    // A tampered payload: Apple's real signature over other claims.
    const tamperedClaims = jsonToBase64url({ iss: "https://appleid.apple.com", aud: BUNDLE_ID, iat: nowSeconds(), events: { type: "consent-revoked", sub: nextSub() } });
    const signature = valid.payload.split(".")[2];
    await refuses(JSON.stringify({ payload: `${header}.${tamperedClaims}.${signature}` }), 1);
    // Signed by another key under Apple's kid (the list is kept from the request before).
    await refuses(await notice("consent-revoked", sub, { key: otherPrivate }), 0);

    expect((await getSession(phone.bearer))?.user.id).toBe(phone.userId);
  });

  it("a kid Apple does not list: refused; the list is read again at most once a minute", async () => {
    const sub = nextSub();
    const phone = await signInAs(sub);
    const first = await post(await notice("consent-revoked", sub, { header: { kid: "UNKNOWN001" } }));
    expect(first.response.status).toBe(400);
    expect(first.fetched).toEqual([APPLE_KEYS_URL]);
    // Moments later another unknown kid does not make the Worker ask Apple again: 503, try later.
    const second = await post(await notice("consent-revoked", sub, { header: { kid: "UNKNOWN002" } }));
    expect(second.response.status).toBe(503);
    expect(second.fetched).toEqual([]);
    // A kid the kept list has still works without a fetch.
    const known = await post(await notice("email-enabled", sub));
    expect(known.response.status).toBe(200);
    expect(known.fetched).toEqual([]);
    // A minute on, the list is read again.
    const later = Date.now() + KEY_REFETCH_MIN_MS + 1;
    vi.spyOn(Date, "now").mockReturnValue(later);
    const third = await post(await notice("consent-revoked", sub, { header: { kid: "UNKNOWN003" } }));
    expect(third.response.status).toBe(400);
    expect(third.fetched).toEqual([APPLE_KEYS_URL]);
    vi.mocked(Date.now).mockRestore();
    expect((await getSession(phone.bearer))?.user.id).toBe(phone.userId);
  });
});

describe("Apple's key list", () => {
  it("is kept: a second notice costs no fetch", async () => {
    const sub = nextSub();
    expect((await post(await notice("email-enabled", sub))).fetched).toEqual([APPLE_KEYS_URL]);
    expect((await post(await notice("email-enabled", sub))).fetched).toEqual([]);
  });

  it("unreachable, failing, unreadable, too large or redirected: 503 and nothing changes", async () => {
    const sub = nextSub();
    const phone = await signInAs(sub);
    const body = await notice("consent-revoked", sub);
    const answers: KeysAnswer[] = [
      "throw",
      "fail",
      () => new Response("not json", { status: 200 }),
      () => new Response(JSON.stringify({ keys: "no" }), { status: 200 }),
      () => new Response("x".repeat(70 * 1024), { status: 200 }),
      () => new Response(null, { status: 302, headers: { location: "https://evil.example.com/keys" } }),
    ];
    for (const answer of answers) {
      resetAppleKeyCache();
      const { response, fetched } = await post(body, answer);
      expect(response.status).toBe(503);
      expect(await response.json()).toEqual({ error: "unavailable", message: "Try again later" });
      expect(fetched).toEqual([APPLE_KEYS_URL]);
    }
    expect((await getSession(phone.bearer))?.user.id).toBe(phone.userId);
    // Once Apple answers, the same notice goes through.
    resetAppleKeyCache();
    expect((await post(body)).response.status).toBe(200);
    expect(await getSession(phone.bearer)).toBeNull();
  });

  it("while the list is failing, Apple is asked at most once a minute", async () => {
    const body = await notice("consent-revoked", nextSub());
    const first = await post(body, "fail");
    expect(first.response.status).toBe(503);
    expect(first.fetched).toEqual([APPLE_KEYS_URL]);
    const second = await post(body, "fail");
    expect(second.response.status).toBe(503);
    expect(second.fetched).toEqual([]);
    // A minute on, it is asked again.
    vi.spyOn(Date, "now").mockReturnValue(Date.now() + KEY_REFETCH_MIN_MS + 1);
    const third = await post(body);
    expect(third.fetched).toEqual([APPLE_KEYS_URL]);
    expect(third.response.status).toBe(200);
  });

  it("a list that never finishes is cut off by the deadline: 503", async () => {
    appleKeysDeadline.ms = 50;
    const stalled = () => new Response(new ReadableStream({ start() {} }), { status: 200 });
    const { response } = await post(await notice("consent-revoked", nextSub()), stalled);
    expect(response.status).toBe(503);
  });

  it("a key of another type or use is not used", async () => {
    const sub = nextSub();
    const phone = await signInAs(sub);
    const { response } = await post(await notice("consent-revoked", sub), () => new Response(JSON.stringify({ keys: [{ ...appleJwk, use: "enc" }] }), { status: 200 }));
    expect(response.status).toBe(400);
    expect((await getSession(phone.bearer))?.user.id).toBe(phone.userId);
  });
});

describe("notices arriving together (task 248)", () => {
  /** Stubs Apple's key list for the rest of the test (restored in afterEach); returns the URLs fetched. */
  function stubKeys(answer: () => Response | Promise<Response>) {
    const fetched: string[] = [];
    vi.spyOn(globalThis, "fetch").mockImplementation(async (url, init) => {
      const request = new Request(url, init);
      fetched.push(request.url);
      if (request.url !== APPLE_KEYS_URL) return new Response("unexpected", { status: 500 });
      return answer();
    });
    return fetched;
  }
  const send = (body: string) =>
    app.request(`${BASE}${APPLE_SIGN_IN_NOTIFICATIONS_PATH}`, { method: "POST", headers: { "content-type": "application/json" }, body }, env as unknown as CloudflareBindings);
  /** Apple's list, answered only once `release` is called. */
  function gated() {
    let release!: () => void;
    const gate = new Promise<void>((resolve) => (release = resolve));
    const answer = async () => {
      await gate;
      return new Response(JSON.stringify({ keys: [appleJwk] }), { status: 200 });
    };
    return { answer, release };
  }
  const settle = () => new Promise((resolve) => setTimeout(resolve, 100));

  it("two valid notices on a cold cache: both 200 with one fetch, both people signed out", async () => {
    const a = nextSub();
    const b = nextSub();
    const phoneA = await signInAs(a);
    const phoneB = await signInAs(b);
    const bodyA = await notice("consent-revoked", a);
    const bodyB = await notice("consent-revoked", b);
    const { answer, release } = gated();
    const fetched = stubKeys(answer);
    const first = send(bodyA);
    await vi.waitFor(() => expect(fetched.length).toBe(1));
    const second = send(bodyB);
    await settle();
    release();
    const [responseA, responseB] = await Promise.all([first, second]);
    expect([responseA.status, responseB.status]).toEqual([200, 200]);
    expect(fetched).toEqual([APPLE_KEYS_URL]);
    expect(await getSession(phoneA.bearer)).toBeNull();
    expect(await getSession(phoneB.bearer)).toBeNull();
  });

  it("a forged unknown kid's fetch in flight on a cold cache: a real notice waits for it and gets 200", async () => {
    const sub = nextSub();
    const phone = await signInAs(sub);
    const forgedBody = await notice("consent-revoked", sub, { header: { kid: "ATTACK0248" } });
    const realBody = await notice("consent-revoked", sub);
    const { answer, release } = gated();
    const fetched = stubKeys(answer);
    const forged = send(forgedBody);
    await vi.waitFor(() => expect(fetched.length).toBe(1));
    const real = send(realBody);
    await settle();
    release();
    const [forgedResponse, realResponse] = await Promise.all([forged, real]);
    expect(forgedResponse.status).toBe(400);
    expect(realResponse.status).toBe(200);
    expect(fetched).toEqual([APPLE_KEYS_URL]);
    expect(await getSession(phone.bearer)).toBeNull();
  });

  it("a fetch that never settles (ignoring its abort): every waiter gets 503 by the deadline; a minute on, one new fetch", async () => {
    appleKeysDeadline.ms = 50;
    const sub = nextSub();
    const phone = await signInAs(sub);
    const body = await notice("consent-revoked", sub);
    const hung = stubKeys(() => new Promise<Response>(() => {}));
    const started = Date.now();
    const responses = await Promise.all([send(body), send(body), send(body)]);
    expect(responses.map((response) => response.status)).toEqual([503, 503, 503]);
    expect(Date.now() - started).toBeLessThan(4000);
    expect(hung).toEqual([APPLE_KEYS_URL]);
    vi.restoreAllMocks();
    // Within the minute: no new fetch, still 503.
    const held = stubKeys(() => new Response(JSON.stringify({ keys: [appleJwk] }), { status: 200 }));
    expect((await send(body)).status).toBe(503);
    expect(held).toEqual([]);
    vi.restoreAllMocks();
    vi.spyOn(Date, "now").mockReturnValue(Date.now() + KEY_REFETCH_MIN_MS + 1);
    const later = stubKeys(() => new Response(JSON.stringify({ keys: [appleJwk] }), { status: 200 }));
    expect((await send(body)).status).toBe(200);
    expect(later).toEqual([APPLE_KEYS_URL]);
    expect(await getSession(phone.bearer)).toBeNull();
  }, 15_000);

  it("past the hour with Apple failing: the held list is used; a kid it lacks is 503", async () => {
    const sub = nextSub();
    const phone = await signInAs(sub);
    expect((await post(await notice("email-enabled", sub))).response.status).toBe(200);
    vi.spyOn(Date, "now").mockReturnValue(Date.now() + KEY_CACHE_MS + 1);
    const fetched = stubKeys(() => new Response("busy", { status: 503 }));
    expect((await send(await notice("consent-revoked", sub))).status).toBe(200);
    expect(fetched).toEqual([APPLE_KEYS_URL]);
    expect(await getSession(phone.bearer)).toBeNull();
    // Within the minute, held back: the held key still works with no fetch; an unknown kid is 503.
    expect((await send(await notice("email-enabled", sub))).status).toBe(200);
    expect((await send(await notice("consent-revoked", sub, { header: { kid: "UNKNOWN248" } }))).status).toBe(503);
    expect(fetched).toEqual([APPLE_KEYS_URL]);
  });

  it("past the hour, a new list without the held kid: that key is not used again", async () => {
    const sub = nextSub();
    const phone = await signInAs(sub);
    expect((await post(await notice("email-enabled", sub))).response.status).toBe(200);
    vi.spyOn(Date, "now").mockReturnValue(Date.now() + KEY_CACHE_MS + 1);
    const fetched = stubKeys(() => new Response(JSON.stringify({ keys: [{ ...appleJwk, kid: "ROTATED248" }] }), { status: 200 }));
    expect((await send(await notice("consent-revoked", sub))).status).toBe(400);
    expect(fetched).toEqual([APPLE_KEYS_URL]);
    expect((await getSession(phone.bearer))?.user.id).toBe(phone.userId);
  });
});

describe("the route", () => {
  it("a database failure is 503 with a fixed line", async () => {
    const logs = captureConsole();
    const sub = nextSub();
    const broken = {
      ...env,
      DB: {
        prepare() {
          throw new Error(`D1_ERROR near ${sub}`);
        },
      },
    } as unknown as CloudflareBindings;
    const { response } = await post(await notice("consent-revoked", sub), "ok", broken);
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual({ error: "unavailable", message: "Try again later" });
    expect(logs.text()).toContain("apple-sign-in-notify: database failed; sessions not ended");
    expect(logs.text()).not.toContain(sub);
  });

  it("shares the App Store notifications' per-address limiter", async () => {
    const refused = { limit: async () => ({ success: false }) };
    const limited = { ...env, [RATE_LIMITS.appleNotify.binding]: refused } as unknown as CloudflareBindings;
    const { response, fetched } = await post(await notice("consent-revoked", nextSub()), "ok", limited, { "cf-connecting-ip": "192.0.2.1" });
    expect(response.status).toBe(429);
    expect(fetched).toEqual([]);
  });

  it("a body over 64 KB is refused before anything is read", async () => {
    const { response, fetched } = await post(JSON.stringify({ payload: "x".repeat(70 * 1024) }));
    expect(response.status).toBe(400);
    expect(fetched).toEqual([]);
  });

  it("only POST", async () => {
    const response = await app.request(`${BASE}${APPLE_SIGN_IN_NOTIFICATIONS_PATH}`, { method: "GET" }, env as unknown as CloudflareBindings);
    expect(response.status).toBe(404);
  });
});
