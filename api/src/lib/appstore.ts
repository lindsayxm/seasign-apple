// Asking Apple for a subscription's current state: the App Store Server API's
// Get All Subscription Statuses (task 227; plan plans/2026-11-27-two-tiers-
// and-own-ai-key.md; the user's choice in memory/decisions/2026-11-27-user-
// decisions.md: the server asks Apple rather than validating certificate
// chains). Plain fetch; the request token is signed with WebCrypto by the
// signer the APNs sender uses. No package.
//
// Apple docs read on 2026-11-27 (sosumi):
// - Get All Subscription Statuses:
//   https://developer.apple.com/documentation/appstoreserverapi/get-all-subscription-statuses
//   GET https://api.storekit.apple.com/inApps/v1/subscriptions/{anyTransactionId}
//   (sandbox: api.storekit-sandbox.apple.com). Any original transaction ID,
//   transaction ID or app transaction ID of the customer. 200 StatusResponse;
//   400 invalid app identifier / transaction ID / status; 401 the JWT is
//   invalid; 404 AccountNotFound(Retryable), AppNotFound(Retryable),
//   TransactionIdNotFound; 429 rate limit; 500 GeneralInternal(Retryable).
// - TransactionIdNotFoundError: errorCode 4040010. "Don't unlock the service
//   ... unless you successfully resolve this error": check the bid and that
//   the request went to the environment (production or sandbox) that made the
//   transaction. Hence: production first, the sandbox host only on 4040010.
// - Generating JSON Web Tokens for API requests: header {alg ES256, kid,
//   typ JWT}; claims {iss issuer ID, iat, exp (at most 60 minutes after iat),
//   aud "appstoreconnect-v1", bid bundle ID}. "Generate a new signed JWT for
//   each new request."
// - StatusResponse {environment, bundleId, appAppleId, data: [{subscription
//   GroupIdentifier, lastTransactions: [{originalTransactionId, status,
//   signedTransactionInfo, signedRenewalInfo}]}]}; status 1 active, 2 expired,
//   3 billing retry, 4 Billing Grace Period, 5 revoked.
// - JWSTransactionDecodedPayload: appAccountToken (omitted when the app gave
//   none), bundleId, environment, expiresDate, isUpgraded (present only when
//   true: "look for another transaction that has a subscription with a higher
//   level of service"), originalTransactionId, productId, revocationDate,
//   signedDate ("the UNIX time, in milliseconds, that the App Store signed the
//   JWS data"; nothing more is said). The renewal info's autoRenewProductId is
//   the product of the NEXT period (a downgrade shows there); the current
//   product is the transaction's productId.
//
// Trust: the answer comes over TLS from Apple's own host, in answer to a
// request signed with the user's In-App Purchase key, so the JWS payloads are
// read without checking their certificate chains (the decision above).
// Everything in them is still checked for shape, and the answer's bundle ID
// and environment must agree with ours, the payloads' and the host asked.
//
// The secrets (APPSTORE_KEY, APPSTORE_KEY_ID, APPSTORE_ISSUER_ID), the
// request JWT, the transaction ID and the purchase token never appear in a
// log line, an error or a return value other than the parsed facts.
import { signEs256Jwt } from "./apns.ts";
import type { AppleEnvironment, EntitlementState } from "./entitlements.ts";

export const APPSTORE_HOSTS: Readonly<Record<AppleEnvironment, string>> = Object.freeze({
  Production: "https://api.storekit.apple.com",
  Sandbox: "https://api.storekit-sandbox.apple.com",
});

/** Apple's TransactionIdNotFoundError code: the only answer that sends the request on to the sandbox host. */
export const TRANSACTION_ID_NOT_FOUND = 4040010;
/** Time allowed for the whole lookup, both hosts included. */
export const APPSTORE_TIMEOUT_MS = 8000;
/** The deadline in use. Only the tests change it. */
export const appStoreDeadline = { ms: APPSTORE_TIMEOUT_MS };
/** The largest answer read from Apple. One customer's subscriptions in one group are a few KB. */
export const MAX_ANSWER_BYTES = 256 * 1024;
/** Lifetime of the request token (Apple allows up to 60 minutes; one request needs seconds). */
const TOKEN_LIFETIME_S = 5 * 60;
/** Apple's transaction identifiers are decimal digit strings. */
export const TRANSACTION_ID_PATTERN = /^[0-9]{1,32}$/;

export type AppStoreConfig = { key: string; keyId: string; issuerId: string; bundleId: string };

/** The App Store Server API settings from the environment, or null when any is missing or empty. */
export function appStoreConfig(env: Partial<CloudflareBindings> | undefined): AppStoreConfig | null {
  const key = env?.APPSTORE_KEY;
  const keyId = env?.APPSTORE_KEY_ID;
  const issuerId = env?.APPSTORE_ISSUER_ID;
  const bundleId = env?.APPLE_APP_BUNDLE_ID;
  if (typeof key !== "string" || typeof keyId !== "string" || typeof issuerId !== "string" || typeof bundleId !== "string") return null;
  if (!key.trim() || !keyId.trim() || !issuerId.trim() || !bundleId.trim()) return null;
  return { key, keyId: keyId.trim(), issuerId: issuerId.trim(), bundleId: bundleId.trim() };
}

/** Our words for Apple's status 1 to 5. Any other value is unreadable. */
const STATES: Readonly<Record<number, EntitlementState>> = Object.freeze({
  1: "active",
  2: "expired",
  3: "billing_retry",
  4: "grace_period",
  5: "revoked",
});

/** One subscription in Apple's answer, read from `lastTransactions` and its signed payloads. */
export type AppleSubscription = {
  originalTransactionId: string;
  state: EntitlementState;
  /** The environment of the answer (checked to equal the payload's and the host's). */
  environment: AppleEnvironment;
  /** The transaction payload's bundle ID. */
  bundleId: string;
  /** The current product: the latest transaction's productId. */
  productId: string;
  /** The purchase token the app passed at purchase, or null when the transaction has none. */
  appAccountToken: string | null;
  expiresAt: number | null;
  revokedAt: number | null;
  /** The later of the transaction's and the renewal info's signedDate. */
  signedAt: number;
  /**
   * The transaction's own signedDate (task 228). An answer without a
   * revocation replaces a stored revocation only when this is later than
   * what is stored, so renewal info re-signed later cannot carry an old,
   * pre-revocation transaction over a refund.
   */
  transactionSignedAt: number;
  /** True when Apple marks this transaction as upgraded to another subscription: it grants nothing. Any value but an absent field or `false` counts (task 228). */
  isUpgraded: boolean;
};

export type StatusLookup =
  /** Apple answered with the customer's subscriptions (possibly none). */
  | { outcome: "found"; environment: AppleEnvironment; bundleId: string; subscriptions: AppleSubscription[] }
  /** Neither host knows the transaction ID (or Apple refused it as malformed). */
  | { outcome: "not_found" }
  /** Unreachable, timed out, a refused key (401), a rate limit, a server error, any other answer, or an answer that could not be read. */
  | { outcome: "unavailable" };

const base64url = (text: string): string | null => {
  if (!/^[A-Za-z0-9_-]*$/.test(text)) return null;
  try {
    const binary = atob(text.replace(/-/g, "+").replace(/_/g, "/") + "=".repeat((4 - (text.length % 4)) % 4));
    const bytes = Uint8Array.from(binary, (char) => char.charCodeAt(0));
    return new TextDecoder("utf-8", { fatal: true, ignoreBOM: false }).decode(bytes);
  } catch {
    return null;
  }
};

const isObject = (value: unknown): value is Record<string, unknown> => typeof value === "object" && value !== null && !Array.isArray(value);

/** The payload of a compact JWS, unverified (see Trust above), or null when it is not one. */
export function jwsPayload(jws: unknown): Record<string, unknown> | null {
  if (typeof jws !== "string" || jws.length > MAX_ANSWER_BYTES) return null;
  const parts = jws.split(".");
  if (parts.length !== 3) return null;
  const text = base64url(parts[1]!);
  if (text === null) return null;
  try {
    const payload: unknown = JSON.parse(text);
    return isObject(payload) ? payload : null;
  } catch {
    return null;
  }
}

/** Unix milliseconds as Apple gives them: a whole, positive number. Anything else is unreadable. */
const msTime = (value: unknown): number | null => (typeof value === "number" && Number.isSafeInteger(value) && value > 0 ? value : null);

/** Thrown inside this module only: the answer could not be read or does not agree with itself. */
class Unreadable extends Error {}

/** One `lastTransactions` item, checked against the answer's environment. */
function readItem(item: unknown, environment: AppleEnvironment): AppleSubscription {
  if (!isObject(item)) throw new Unreadable();
  const originalTransactionId = item.originalTransactionId;
  if (typeof originalTransactionId !== "string" || !TRANSACTION_ID_PATTERN.test(originalTransactionId)) throw new Unreadable();
  const status = item.status;
  const state = typeof status === "number" && Object.hasOwn(STATES, status) ? STATES[status] : undefined;
  if (!state) throw new Unreadable();
  const transaction = jwsPayload(item.signedTransactionInfo);
  if (!transaction) throw new Unreadable();
  if (transaction.originalTransactionId !== originalTransactionId) throw new Unreadable();
  if (transaction.environment !== environment) throw new Unreadable();
  const { bundleId, productId } = transaction;
  if (typeof bundleId !== "string" || typeof productId !== "string") throw new Unreadable();
  const token = transaction.appAccountToken;
  if (token !== undefined && token !== null && typeof token !== "string") throw new Unreadable();
  const expiresAt = transaction.expiresDate === undefined || transaction.expiresDate === null ? null : msTime(transaction.expiresDate);
  if (expiresAt === null && transaction.expiresDate !== undefined && transaction.expiresDate !== null) throw new Unreadable();
  const revokedAt = transaction.revocationDate === undefined || transaction.revocationDate === null ? null : msTime(transaction.revocationDate);
  if (revokedAt === null && transaction.revocationDate !== undefined && transaction.revocationDate !== null) throw new Unreadable();
  const transactionSigned = msTime(transaction.signedDate);
  if (transactionSigned === null) throw new Unreadable();
  // The renewal info is optional; when present it must be readable, and its
  // signedDate counts too (a billing retry or a recovery may re-sign only it).
  let signedAt = transactionSigned;
  if (item.signedRenewalInfo !== undefined && item.signedRenewalInfo !== null) {
    const renewal = jwsPayload(item.signedRenewalInfo);
    if (!renewal) throw new Unreadable();
    if (renewal.originalTransactionId !== undefined && renewal.originalTransactionId !== originalTransactionId) throw new Unreadable();
    if (renewal.environment !== undefined && renewal.environment !== environment) throw new Unreadable();
    const renewalSigned = renewal.signedDate === undefined ? null : msTime(renewal.signedDate);
    if (renewal.signedDate !== undefined && renewalSigned === null) throw new Unreadable();
    if (renewalSigned !== null && renewalSigned > signedAt) signedAt = renewalSigned;
  }
  return {
    originalTransactionId,
    // A transaction carrying a revocation is revoked whatever status came
    // with it: an answer that disagrees with itself fails closed (task 228).
    state: revokedAt !== null ? "revoked" : state,
    environment,
    bundleId,
    productId,
    appAccountToken: typeof token === "string" && token.length > 0 ? token : null,
    expiresAt,
    revokedAt,
    signedAt,
    transactionSignedAt: transactionSigned,
    // Apple sends the field only when true; anything present but `false` is
    // read as upgraded, so an odd value never links or keeps a row (task 228).
    isUpgraded: transaction.isUpgraded !== undefined && transaction.isUpgraded !== false,
  };
}

/** A StatusResponse body asked of `environment`'s host, or Unreadable. */
function readStatusResponse(body: unknown, environment: AppleEnvironment): Extract<StatusLookup, { outcome: "found" }> {
  if (!isObject(body)) throw new Unreadable();
  if (body.environment !== environment) throw new Unreadable();
  if (typeof body.bundleId !== "string") throw new Unreadable();
  const data = body.data === undefined ? [] : body.data;
  if (!Array.isArray(data)) throw new Unreadable();
  const subscriptions: AppleSubscription[] = [];
  for (const group of data) {
    if (!isObject(group)) throw new Unreadable();
    const items = group.lastTransactions === undefined ? [] : group.lastTransactions;
    if (!Array.isArray(items)) throw new Unreadable();
    for (const item of items) subscriptions.push(readItem(item, environment));
  }
  // One subscription listed twice is an answer that may disagree with itself
  // (task 228's review): unreadable, so nothing is confirmed or written.
  if (new Set(subscriptions.map((s) => s.originalTransactionId)).size !== subscriptions.length) throw new Unreadable();
  return { outcome: "found", environment, bundleId: body.bundleId, subscriptions };
}

/** The request token: ES256, new for each lookup. Throws (with nothing of the key) when the key cannot be used. */
export function appStoreToken(config: AppStoreConfig, now = Date.now()): Promise<string> {
  const iat = Math.floor(now / 1000);
  return signEs256Jwt(
    config.key,
    { alg: "ES256", kid: config.keyId, typ: "JWT" },
    { iss: config.issuerId, iat, exp: iat + TOKEN_LIFETIME_S, aud: "appstoreconnect-v1", bid: config.bundleId },
  );
}

/** The body of an answer, at most MAX_ANSWER_BYTES, or null when it is larger or cannot be read. */
async function readCapped(response: Response): Promise<string | null> {
  const declared = Number(response.headers.get("content-length"));
  if (Number.isFinite(declared) && declared > MAX_ANSWER_BYTES) {
    void response.body?.cancel().catch(() => {});
    return null;
  }
  if (!response.body) return "";
  const reader = response.body.getReader();
  const chunks: Uint8Array[] = [];
  let size = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    size += value.byteLength;
    if (size > MAX_ANSWER_BYTES) {
      await reader.cancel().catch(() => {});
      return null;
    }
    chunks.push(value);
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

type HostAnswer = { kind: "found"; lookup: Extract<StatusLookup, { outcome: "found" }> } | { kind: "not_found_here" } | { kind: "not_found" } | { kind: "unavailable"; why: string };

/** One GET to one host. Throws when it is unreachable or the deadline passes. */
async function askHost(environment: AppleEnvironment, token: string, transactionId: string, signal: AbortSignal): Promise<HostAnswer> {
  const response = await fetch(`${APPSTORE_HOSTS[environment]}/inApps/v1/subscriptions/${transactionId}`, {
    method: "GET",
    headers: { authorization: `Bearer ${token}`, accept: "application/json" },
    redirect: "manual",
    signal,
  });
  const text = await readCapped(response);
  if (response.status === 200) {
    if (text === null) return { kind: "unavailable", why: "answer too large or not text" };
    let body: unknown;
    try {
      body = JSON.parse(text);
    } catch {
      return { kind: "unavailable", why: "answer not JSON" };
    }
    try {
      return { kind: "found", lookup: readStatusResponse(body, environment) };
    } catch {
      return { kind: "unavailable", why: "answer unreadable" };
    }
  }
  if (response.status === 404 || response.status === 400) {
    let code: unknown;
    try {
      code = text === null ? undefined : (JSON.parse(text) as { errorCode?: unknown }).errorCode;
    } catch {
      code = undefined;
    }
    if (response.status === 404 && code === TRANSACTION_ID_NOT_FOUND) return { kind: "not_found_here" };
    // 400 InvalidTransactionIdError (4000006): the ID is not one Apple accepts.
    if (response.status === 400 && code === 4000006) return { kind: "not_found" };
    // Account or app not found (some retryable), or another 400: not an answer about this transaction.
    return { kind: "unavailable", why: `status ${response.status}${typeof code === "number" ? ` code ${code}` : ""}` };
  }
  return { kind: "unavailable", why: `status ${response.status}` };
}

/**
 * The customer's subscriptions, asked of the production host and, only when
 * it answers TransactionIdNotFoundError (4040010), of the sandbox host. One
 * deadline covers both. Never throws. Logs one fixed line per failure with
 * the HTTP status and Apple's numeric error code only.
 *
 * `only` (task 228, re-checks of a stored row): ask that environment's host
 * alone, the one Apple's earlier answer named, so a sandbox row costs no
 * production request; its TransactionIdNotFoundError is then not_found.
 */
export async function getAllSubscriptionStatuses(config: AppStoreConfig, transactionId: string, now = Date.now(), only?: AppleEnvironment): Promise<StatusLookup> {
  if (!TRANSACTION_ID_PATTERN.test(transactionId)) return { outcome: "not_found" };
  // A new token for each request, as Apple's page asks. The first is made
  // before any fetch, so a key that cannot be used never reaches Apple.
  const sign = async (at: number): Promise<string | null> => {
    try {
      return await appStoreToken(config, at);
    } catch {
      console.error("appstore: the In-App Purchase key could not be used");
      return null;
    }
  };
  let token = await sign(now);
  if (token === null) return { outcome: "unavailable" };
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), appStoreDeadline.ms);
  try {
    const hosts: readonly AppleEnvironment[] = only ? [only] : ["Production", "Sandbox"];
    for (const environment of hosts) {
      if (environment === "Sandbox" && hosts.length > 1) {
        token = await sign(Date.now());
        if (token === null) return { outcome: "unavailable" };
      }
      const answer = await askHost(environment, token, transactionId, controller.signal);
      if (answer.kind === "found") return answer.lookup;
      if (answer.kind === "not_found") return { outcome: "not_found" };
      if (answer.kind === "unavailable") {
        console.error(`appstore: ${environment} lookup failed: ${answer.why}`);
        return { outcome: "unavailable" };
      }
      // not_found_here: on to the sandbox host; after it, not found anywhere.
    }
    return { outcome: "not_found" };
  } catch {
    // The error's message could carry the URL, which carries the transaction ID: not logged.
    console.error(`appstore: lookup failed: ${controller.signal.aborted ? "timed out" : "unreachable"}`);
    return { outcome: "unavailable" };
  } finally {
    clearTimeout(timer);
  }
}
