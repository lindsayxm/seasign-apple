// Calendar links at rest (task 222). A pasted calendar link is a credential:
// a Google secret address, or a published iCloud or Outlook link, opens the
// whole calendar to anyone who has it. So D1 never holds one in plain text.
//
// - AES-256-GCM through WebCrypto, with a new random 96-bit IV for every write.
// - The additional data is `seasign-sync-calendar-link:v1:<user ID>:<row ID>`,
//   so a ciphertext copied to another row or another account does not decrypt.
// - Stored as `v1.<base64 of IV || ciphertext and tag>`; the prefix leaves room
//   for a second key later (rotation is not built).
// - The key is the Worker secret SYNC_ENCRYPTION_KEY: the base64 of exactly 32
//   random bytes, set by the user, never in the repository. Without it, or with
//   anything else, the calendar-link sync routes answer 503 and nothing is
//   read or written (src/routes/sync.ts).
//
// Nothing here logs. Errors are fixed values with no cause, so neither the
// link nor the key can reach a log line or an answer.

const PREFIX = "v1.";
const IV_BYTES = 12;
const KEY_BYTES = 32;

/** Thrown for any failure; carries no detail. */
export class SyncCryptoError extends Error {
  constructor() {
    super("sync-crypto: failed");
    this.name = "SyncCryptoError";
  }
}

const toBase64 = (bytes: Uint8Array) => {
  let text = "";
  for (const byte of bytes) text += String.fromCharCode(byte);
  return btoa(text);
};

function fromBase64(text: string): Uint8Array | null {
  if (!/^[A-Za-z0-9+/]*={0,2}$/.test(text) || text.length % 4 !== 0) return null;
  try {
    const binary = atob(text);
    const bytes = new Uint8Array(binary.length);
    for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
    return bytes;
  } catch {
    return null;
  }
}

/**
 * The AES-GCM key from SYNC_ENCRYPTION_KEY, or null when it is missing or is
 * not the standard base64 of exactly 32 bytes (surrounding white space is
 * allowed). Never logs the value.
 */
export async function calendarLinkKey(env: Partial<CloudflareBindings>): Promise<CryptoKey | null> {
  const value = env.SYNC_ENCRYPTION_KEY;
  if (typeof value !== "string") return null;
  const bytes = fromBase64(value.trim());
  if (!bytes || bytes.length !== KEY_BYTES) return null;
  try {
    return await crypto.subtle.importKey("raw", bytes, { name: "AES-GCM" }, false, ["encrypt", "decrypt"]);
  } catch {
    return null;
  }
}

const additionalData = (userId: string, rowId: string) => new TextEncoder().encode(`seasign-sync-calendar-link:v1:${userId}:${rowId}`);

/** The stored form of `link` for this account and row. Throws SyncCryptoError only. */
export async function encryptCalendarLink(key: CryptoKey, userId: string, rowId: string, link: string): Promise<string> {
  try {
    const iv = crypto.getRandomValues(new Uint8Array(IV_BYTES));
    const sealed = new Uint8Array(await crypto.subtle.encrypt({ name: "AES-GCM", iv, additionalData: additionalData(userId, rowId) }, key, new TextEncoder().encode(link)));
    const out = new Uint8Array(IV_BYTES + sealed.length);
    out.set(iv, 0);
    out.set(sealed, IV_BYTES);
    return PREFIX + toBase64(out);
  } catch {
    throw new SyncCryptoError();
  }
}

/** The link back from its stored form, for this account and row. Throws SyncCryptoError on any failure (another key, another row, a damaged value). */
export async function decryptCalendarLink(key: CryptoKey, userId: string, rowId: string, stored: string): Promise<string> {
  try {
    if (!stored.startsWith(PREFIX)) throw new SyncCryptoError();
    const bytes = fromBase64(stored.slice(PREFIX.length));
    if (!bytes || bytes.length <= IV_BYTES + 16) throw new SyncCryptoError();
    const plain = await crypto.subtle.decrypt({ name: "AES-GCM", iv: bytes.slice(0, IV_BYTES), additionalData: additionalData(userId, rowId) }, key, bytes.slice(IV_BYTES));
    return new TextDecoder("utf-8", { fatal: true, ignoreBOM: false }).decode(plain);
  } catch {
    throw new SyncCryptoError();
  }
}
