// Revoking Sign in with Apple at account deletion (task 223; the user's
// decision of 2026-11-27: deletion revokes Sign in with Apple access
// automatically). Apple's pages, read 2026-11-27 through the sosumi server:
//
// - TN3194 (Handling account deletions and revoking tokens for Sign in with
//   Apple): `/auth/revoke` is the only way to invalidate a person's tokens
//   without their action, and needs a refresh token or an access token. This
//   server keeps no Apple token (task 13), so the phone asks for Sign in with
//   Apple once more at deletion and sends the fresh authorization code.
//   Without one, the account is still deleted and the person is directed to
//   remove the app under Settings > Apple Account > Sign in with Apple.
// - Token validation (Sign in with Apple REST API):
//   POST https://appleid.apple.com/auth/token, form-encoded `client_id`,
//   `client_secret`, `code`, `grant_type=authorization_code`; `redirect_uri`
//   only if the authorization request had one (the native flow has none).
//   The answer (TokenResponse) holds `access_token`, `refresh_token`,
//   `id_token`.
// - Token revocation: POST https://appleid.apple.com/auth/revoke, form-encoded
//   `client_id`, `client_secret`, `token`, `token_type_hint` (refresh_token or
//   access_token); 200 with no body when the token is invalidated or already
//   was. Errors are an ErrorResponse `{error}` with one of invalid_request,
//   invalid_client, invalid_grant, unauthorized_client,
//   unsupported_grant_type, invalid_scope (TN3107).
// - Creating a client secret: a JWT signed ES256 (P-256, SHA-256) with the
//   Sign in with Apple private key; header `alg` ES256 and `kid` (the key's
//   10-character ID); claims `iss` (the 10-character Team ID), `iat`, `exp`
//   (at most 15777000 s, six months, ahead), `aud` https://appleid.apple.com,
//   `sub` the same App ID or Services ID used as `client_id`. A native app's
//   client_id is its App ID, the bundle ID (the identity token's `aud`).
//   Here a new secret lives 5 minutes, made per deletion.
//
// What this code adds: before revoking, the `id_token` in Apple's token
// answer must name this account's Apple `sub` and our bundle ID, so a code
// from another Apple account can never revoke that account's access through
// this one's deletion (it was read straight from Apple over TLS, so its
// signature is not checked again).
//
// Fixed host, no redirects followed, one 8 s deadline for both calls and the
// reading of their answers (task 234: a body that never ends is cancelled
// when it fires, so DELETE /v1/account always answers), answers capped at
// 64 KB. Nothing of the code, the tokens, the secret or the key is
// ever logged or returned: log lines carry the step, the HTTP status and
// Apple's error word when it is one of the six above. Never throws.
import { pemBytes, signEs256Jwt } from "./apns.ts";

export const APPLE_ID_ORIGIN = "https://appleid.apple.com";
const TOKEN_URL = `${APPLE_ID_ORIGIN}/auth/token`;
const REVOKE_URL = `${APPLE_ID_ORIGIN}/auth/revoke`;

/** One deadline for the exchange and the revocation together. */
export const APPLE_REVOKE_TIMEOUT_MS = 8000;
/** Overridable by the tests. */
export const appleRevokeDeadline = { ms: APPLE_REVOKE_TIMEOUT_MS };
const MAX_ANSWER_BYTES = 64 * 1024;
const CLIENT_SECRET_LIFETIME_S = 300;
const APPLE_ERRORS = new Set(["invalid_request", "invalid_client", "invalid_grant", "unauthorized_client", "unsupported_grant_type", "invalid_scope"]);

export type SignInWithAppleConfig = { key: string; keyId: string; teamId: string; clientId: string };

/** The Sign in with Apple settings, or null when any is missing, empty or unusable. */
export function signInWithAppleConfig(env: Partial<CloudflareBindings> | undefined): SignInWithAppleConfig | null {
  const key = env?.APPLE_SIGN_IN_KEY;
  const keyId = env?.APPLE_SIGN_IN_KEY_ID;
  const teamId = env?.APPLE_SIGN_IN_TEAM_ID;
  const clientId = env?.APPLE_APP_BUNDLE_ID;
  if (typeof key !== "string" || typeof keyId !== "string" || typeof teamId !== "string" || typeof clientId !== "string") return null;
  if (!key.trim() || !keyId.trim() || !teamId.trim() || !clientId.trim() || !pemBytes(key)) return null;
  return { key, keyId: keyId.trim(), teamId: teamId.trim(), clientId: clientId.trim() };
}

/**
 * revoked: Apple confirmed the revocation.
 * other_account: Apple's token answer named another Apple account or app; nothing revoked.
 * failed: the key could not be used, Apple refused or failed, or the deadline passed.
 */
export type RevokeOutcome = "revoked" | "other_account" | "failed";

function clientSecret(config: SignInWithAppleConfig, now: number): Promise<string> {
  const iat = Math.floor(now / 1000);
  return signEs256Jwt(
    config.key,
    { alg: "ES256", kid: config.keyId },
    { iss: config.teamId, iat, exp: iat + CLIENT_SECRET_LIFETIME_S, aud: APPLE_ID_ORIGIN, sub: config.clientId },
  );
}

/** Thrown by readCapped when the deadline ends the body read; the caller's catch logs "timed out". */
class DeadlinePassed extends Error {}

/**
 * The body as text, at most MAX_ANSWER_BYTES, or null when larger or
 * unreadable. The deadline's signal covers the read as well as the fetch
 * (task 234): an answer whose body stalls or never ends is cancelled when it
 * fires, and DeadlinePassed is thrown. Also reads Apple's key list for
 * Sign in with Apple notices (task 232).
 */
export async function readCapped(response: Response, signal: AbortSignal): Promise<string | null> {
  const declared = Number(response.headers.get("content-length"));
  if (Number.isFinite(declared) && declared > MAX_ANSWER_BYTES) {
    void response.body?.cancel().catch(() => {});
    return null;
  }
  if (!response.body) return "";
  if (signal.aborted) {
    void response.body.cancel().catch(() => {});
    throw new DeadlinePassed();
  }
  const reader = response.body.getReader();
  const onAbort = () => void reader.cancel().catch(() => {});
  signal.addEventListener("abort", onAbort);
  const chunks: Uint8Array[] = [];
  let size = 0;
  try {
    for (;;) {
      const { done, value } = await reader.read();
      // A read cut short by the cancel above can resolve as done: never take that for the whole body.
      if (signal.aborted) throw new DeadlinePassed();
      if (done) break;
      size += value.byteLength;
      if (size > MAX_ANSWER_BYTES) {
        await reader.cancel().catch(() => {});
        return null;
      }
      chunks.push(value);
    }
  } finally {
    signal.removeEventListener("abort", onAbort);
  }
  const bytes = new Uint8Array(size);
  let offset = 0;
  for (const chunk of chunks) {
    bytes.set(chunk, offset);
    offset += chunk.byteLength;
  }
  try {
    return new TextDecoder("utf-8", { fatal: true, ignoreBOM: false }).decode(bytes);
  } catch {
    return null;
  }
}

/** A fixed log line: the step, the status, and Apple's error word when it is a known one. */
function logFailure(step: "token" | "revoke", response: Response, text: string | null): void {
  let word = "";
  try {
    const error = text ? (JSON.parse(text) as { error?: unknown }).error : undefined;
    if (typeof error === "string" && APPLE_ERRORS.has(error)) word = ` ${error}`;
  } catch {
    // Not JSON: the status alone.
  }
  console.warn(`account-delete: apple ${step} refused: status ${response.status}${word}`);
}

function post(url: string, form: Record<string, string>, signal: AbortSignal): Promise<Response> {
  return fetch(url, {
    method: "POST",
    headers: { "content-type": "application/x-www-form-urlencoded", accept: "application/json" },
    body: new URLSearchParams(form).toString(),
    redirect: "manual",
    signal,
  });
}

/** The payload of a JWT read from Apple over TLS, or null. */
function jwtClaims(token: string): Record<string, unknown> | null {
  const part = token.split(".")[1];
  if (!part) return null;
  try {
    const binary = atob(part.replace(/-/g, "+").replace(/_/g, "/"));
    const value: unknown = JSON.parse(new TextDecoder().decode(Uint8Array.from(binary, (char) => char.charCodeAt(0))));
    return value && typeof value === "object" && !Array.isArray(value) ? (value as Record<string, unknown>) : null;
  } catch {
    return null;
  }
}

function namesAccount(idToken: unknown, sub: string, clientId: string): boolean {
  if (typeof idToken !== "string") return false;
  const claims = jwtClaims(idToken);
  if (!claims || claims.iss !== APPLE_ID_ORIGIN || claims.sub !== sub) return false;
  const aud = claims.aud;
  return aud === clientId || (Array.isArray(aud) && aud.length === 1 && aud[0] === clientId);
}

/**
 * Exchanges the phone's authorization code for tokens and revokes them, if
 * Apple's answer is about the Apple account `sub` (the deleted account's).
 * Never throws; logs fixed lines only.
 */
export async function revokeAppleAccess(config: SignInWithAppleConfig, code: string, sub: string, now = Date.now()): Promise<RevokeOutcome> {
  let secret: string;
  try {
    secret = await clientSecret(config, now);
  } catch {
    console.error("account-delete: the Sign in with Apple key could not be used");
    return "failed";
  }
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), appleRevokeDeadline.ms);
  try {
    const exchange = await post(TOKEN_URL, { client_id: config.clientId, client_secret: secret, code, grant_type: "authorization_code" }, controller.signal);
    const exchangeText = await readCapped(exchange, controller.signal);
    if (exchange.status !== 200 || exchangeText === null) {
      logFailure("token", exchange, exchangeText);
      return "failed";
    }
    let tokens: Record<string, unknown>;
    try {
      const parsed: unknown = JSON.parse(exchangeText);
      if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) throw new Error("not an object");
      tokens = parsed as Record<string, unknown>;
    } catch {
      console.warn("account-delete: apple token answer unreadable");
      return "failed";
    }
    if (!namesAccount(tokens.id_token, sub, config.clientId)) {
      console.warn("account-delete: apple token answer is for another account or app; not revoked");
      return "other_account";
    }
    const refresh = typeof tokens.refresh_token === "string" && tokens.refresh_token ? tokens.refresh_token : null;
    const access = typeof tokens.access_token === "string" && tokens.access_token ? tokens.access_token : null;
    const token = refresh ?? access;
    if (!token) {
      console.warn("account-delete: apple token answer has no token to revoke");
      return "failed";
    }
    const revoke = await post(
      REVOKE_URL,
      { client_id: config.clientId, client_secret: secret, token, token_type_hint: refresh ? "refresh_token" : "access_token" },
      controller.signal,
    );
    if (revoke.status === 200) {
      // Apple's 200 is the confirmation, and its body is empty: it is not
      // read, so a body that stalls after the 200 cannot turn a revocation
      // that happened into "failed".
      void revoke.body?.cancel().catch(() => {});
      return "revoked";
    }
    logFailure("revoke", revoke, await readCapped(revoke, controller.signal));
    return "failed";
  } catch {
    console.warn(`account-delete: apple ${controller.signal.aborted ? "timed out" : "unreachable"}`);
    return "failed";
  } finally {
    clearTimeout(timer);
  }
}
