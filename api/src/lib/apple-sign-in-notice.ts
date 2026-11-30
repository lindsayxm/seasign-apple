// Sign in with Apple server-to-server notifications (task 232; the user's
// decision of 2026-11-30, memory/decisions/2026-11-30-user-decisions.md: a
// consent-revoked or account-deleted notice ends that person's sessions; the
// account, its data and its subscription stay).
//
// Apple's pages, read 2026-11-30 through the sosumi server:
// - "Processing changes for Sign in with Apple accounts": Apple POSTs
//   `{"payload": "<JWT>"}` to the endpoint set for the App ID. The JWT is a
//   JWS signed by Apple; validate it with the algorithm in its header's `alg`
//   against Apple's public keys. Claims: `iss` https://appleid.apple.com,
//   `aud` the app's (primary) App ID, `iat`, `jti`, and `events` with `type`
//   (`email-enabled`, `email-disabled`, `consent-revoked`, `account-deleted`),
//   `sub` (the Apple user ID, the same `sub` the identity token carries),
//   `event_time`, and for the email events `email` and `is_private_email`.
//   The page shows `events` as an object; real deliveries are widely reported
//   to carry it as a JSON-encoded string, so both are read here (not seen
//   from real Apple: nothing is deployed).
// - "Fetch Apple's public key to verify token signatures"
//   (GET https://appleid.apple.com/auth/keys): a JWK set of RSA keys
//   (`kty`, `kid`, `use`, `alg`, `n`, `e`); "select the key with the matching
//   key identifier (kid)"; the set changes over time.
// The page does not say whether Apple retries a notice that was not answered
// 2xx, nor whether the token carries `exp` (its examples have none).
//
// What is checked, all before anything touches D1: the header's `alg` is
// RS256 (nothing else is accepted, so `none` and HS256 tricks fail), its
// `kid` names one of Apple's current keys, the RSASSA-PKCS1-v1_5 SHA-256
// signature over the exact `header.payload` bytes received is valid with
// that key (Web Crypto, no library), `iss` is https://appleid.apple.com,
// `aud` is our bundle ID, `iat` is a number, and `events` has a `type` and,
// for the two account events, a `sub`.
//
// Apple's key list is fetched with a fixed host, no redirects followed, a 5 s
// deadline and a 64 KB cap, and kept per isolate for an hour. Apple is never
// asked more than once a minute per isolate, whether the last ask failed or
// its list lacked the token's `kid` (meanwhile such notices are answered
// 503), so forged tokens cost Apple one request a minute at most.
import { readCapped } from "./apple-revoke.ts";

export const APPLE_ISSUER = "https://appleid.apple.com";
export const APPLE_KEYS_URL = "https://appleid.apple.com/auth/keys";

/** The longest `payload` read; Apple's notices are well under 2 KB. */
const MAX_PAYLOAD_CHARS = 16 * 1024;
/** Kept keys are used this long before the list is read again. */
export const KEY_CACHE_MS = 60 * 60 * 1000;
/** An unknown `kid` reads the list again at most this often per isolate. */
export const KEY_REFETCH_MIN_MS = 60 * 1000;
/** Overridable by the tests. */
export const appleKeysDeadline = { ms: 5000 };
const MAX_SUB_LENGTH = 255;

/** The account events that end a person's sessions. */
export const SESSION_ENDING_EVENTS = new Set(["consent-revoked", "account-deleted"]);

export type AppleSignInNotice = {
  /** `events.type`, as Apple sent it. */
  type: string;
  /** `events.sub`, the Apple user ID; null when the event carries none. */
  sub: string | null;
  /** `iat` in seconds. */
  issuedAt: number;
};

/**
 * notice: a valid notice from Apple for this app.
 * invalid: not one (unreadable, wrong algorithm, unknown key, bad signature,
 *   another issuer or app, missing claims).
 * unavailable: Apple's key list could not be read, or a key unknown to the
 *   list kept here could not be looked up again yet; nothing was decided.
 */
export type NoticeCheck = { outcome: "notice"; notice: AppleSignInNotice } | { outcome: "invalid" } | { outcome: "unavailable" };

const INVALID = { outcome: "invalid" } as const;
const UNAVAILABLE = { outcome: "unavailable" } as const;

const isObject = (value: unknown): value is Record<string, unknown> => typeof value === "object" && value !== null && !Array.isArray(value);
const BASE64URL = /^[A-Za-z0-9_-]+$/;

function base64urlBytes(part: string): Uint8Array | null {
  if (!BASE64URL.test(part)) return null;
  try {
    const binary = atob(part.replace(/-/g, "+").replace(/_/g, "/"));
    return Uint8Array.from(binary, (char) => char.charCodeAt(0));
  } catch {
    return null;
  }
}

function base64urlJson(part: string): Record<string, unknown> | null {
  const bytes = base64urlBytes(part);
  if (!bytes) return null;
  try {
    const value: unknown = JSON.parse(new TextDecoder("utf-8", { fatal: true, ignoreBOM: false }).decode(bytes));
    return isObject(value) ? value : null;
  } catch {
    return null;
  }
}

/** `events` as an object, whether Apple sent an object or a JSON-encoded string. */
function eventsClaim(value: unknown): Record<string, unknown> | null {
  if (isObject(value)) return value;
  if (typeof value !== "string") return null;
  try {
    const parsed: unknown = JSON.parse(value);
    return isObject(parsed) ? parsed : null;
  } catch {
    return null;
  }
}

function audienceIs(aud: unknown, bundleId: string): boolean {
  return aud === bundleId || (Array.isArray(aud) && aud.length === 1 && aud[0] === bundleId);
}

// ───────────────────────── Apple's keys ─────────────────────────

type KeyCache = { keys: Map<string, CryptoKey>; fetchedAt: number };
let cache: KeyCache | null = null;
/** When the list was last asked for, successfully or not. */
let lastFetchAt = Number.NEGATIVE_INFINITY;

/** For the tests: forget the kept keys and when they were fetched. */
export function resetAppleKeyCache(): void {
  cache = null;
  lastFetchAt = Number.NEGATIVE_INFINITY;
}

/** Apple's key list as verify keys by `kid`, or null when it could not be read. Never throws. */
async function fetchKeys(): Promise<Map<string, CryptoKey> | null> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), appleKeysDeadline.ms);
  try {
    const response = await fetch(APPLE_KEYS_URL, { headers: { accept: "application/json" }, redirect: "manual", signal: controller.signal });
    if (response.status !== 200) {
      void response.body?.cancel().catch(() => {});
      console.warn(`apple-sign-in-notify: key list answered ${response.status}`);
      return null;
    }
    const text = await readCapped(response, controller.signal);
    if (text === null) {
      console.warn("apple-sign-in-notify: key list too large or unreadable");
      return null;
    }
    const parsed: unknown = JSON.parse(text);
    if (!isObject(parsed) || !Array.isArray(parsed.keys)) {
      console.warn("apple-sign-in-notify: key list unreadable");
      return null;
    }
    const keys = new Map<string, CryptoKey>();
    for (const jwk of parsed.keys.slice(0, 20)) {
      if (!isObject(jwk) || jwk.kty !== "RSA" || typeof jwk.kid !== "string" || typeof jwk.n !== "string" || typeof jwk.e !== "string") continue;
      if (jwk.alg !== undefined && jwk.alg !== "RS256") continue;
      if (jwk.use !== undefined && jwk.use !== "sig") continue;
      try {
        // Only the modulus and exponent are imported: nothing else in Apple's JWK can change how the key is used.
        const key = await crypto.subtle.importKey("jwk", { kty: "RSA", n: jwk.n, e: jwk.e }, { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" }, false, ["verify"]);
        keys.set(jwk.kid, key);
      } catch {
        // A key that does not import is skipped.
      }
    }
    return keys;
  } catch {
    console.warn(`apple-sign-in-notify: key list ${controller.signal.aborted ? "timed out" : "unreachable"}`);
    return null;
  } finally {
    clearTimeout(timer);
  }
}

/** The key for `kid`: a CryptoKey, "unknown" (the current list lacks it) or "unavailable". */
async function appleKey(kid: string, now: number): Promise<CryptoKey | "unknown" | "unavailable"> {
  if (cache && now - cache.fetchedAt < KEY_CACHE_MS) {
    const kept = cache.keys.get(kid);
    if (kept) return kept;
  }
  if (now - lastFetchAt < KEY_REFETCH_MIN_MS) {
    // The list was asked for moments ago and either lacks this key or could
    // not be read. Apple is asked again within a minute; until then,
    // unavailable (not invalid), so the notice can be sent again. This holds
    // while Apple's list is failing too, so forgeries never cause more than
    // one fetch a minute per isolate.
    return "unavailable";
  }
  lastFetchAt = now;
  const keys = await fetchKeys();
  if (!keys) return "unavailable";
  cache = { keys, fetchedAt: now };
  return keys.get(kid) ?? "unknown";
}

// ───────────────────────── the notice ─────────────────────────

/**
 * Reads and verifies the body Apple POSTs. `bundleId` is the app's bundle ID
 * (APPLE_APP_BUNDLE_ID). Nothing in the body is used unless the whole token
 * is verified. Never throws.
 */
export async function verifyAppleSignInNotice(body: string, bundleId: string, now = Date.now()): Promise<NoticeCheck> {
  let parsed: unknown;
  try {
    parsed = JSON.parse(body);
  } catch {
    return INVALID;
  }
  if (!isObject(parsed) || typeof parsed.payload !== "string" || parsed.payload.length > MAX_PAYLOAD_CHARS) return INVALID;
  const parts = parsed.payload.split(".");
  if (parts.length !== 3) return INVALID;
  const [headerPart, claimsPart, signaturePart] = parts as [string, string, string];
  const header = base64urlJson(headerPart);
  const claims = base64urlJson(claimsPart);
  const signature = base64urlBytes(signaturePart);
  if (!header || !claims || !signature) return INVALID;
  // Cheap checks first, so a forged or foreign token costs no fetch.
  if (header.alg !== "RS256" || typeof header.kid !== "string" || header.kid.length === 0 || header.kid.length > 64) return INVALID;
  if (header.crit !== undefined) return INVALID;
  if (claims.iss !== APPLE_ISSUER || !audienceIs(claims.aud, bundleId)) return INVALID;
  const iat = claims.iat;
  if (typeof iat !== "number" || !Number.isFinite(iat) || iat <= 0) return INVALID;
  if (typeof claims.exp === "number" && claims.exp * 1000 <= now) return INVALID;
  const events = eventsClaim(claims.events);
  if (!events || typeof events.type !== "string" || events.type.length === 0 || events.type.length > 64) return INVALID;
  const rawSub = events.sub;
  const sub = typeof rawSub === "string" && rawSub.length > 0 && rawSub.length <= MAX_SUB_LENGTH ? rawSub : null;
  if (SESSION_ENDING_EVENTS.has(events.type) && sub === null) return INVALID;

  const key = await appleKey(header.kid, now);
  if (key === "unavailable") return UNAVAILABLE;
  if (key === "unknown") return INVALID;
  let valid = false;
  try {
    valid = await crypto.subtle.verify("RSASSA-PKCS1-v1_5", key, signature, new TextEncoder().encode(`${headerPart}.${claimsPart}`));
  } catch {
    valid = false;
  }
  if (!valid) return INVALID;
  return { outcome: "notice", notice: { type: events.type, sub, issuedAt: iat } };
}
