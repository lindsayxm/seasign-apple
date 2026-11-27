// Row IDs for sync (task 222). Every synced row has a UUID made on the phone;
// the server checks its shape and, for two tables, how it was made, so two
// phones never hold the same thing under two IDs:
//
// - A followed site's ID is the UUIDv5 (RFC 9562, SHA-1) of its page address
//   (`url`, exactly as stored) in SYNC_ID_NAMESPACE. A saved article's ID is
//   the UUIDv5 of its `link`. Following one page, or saving one article, on two
//   phones gives one row, and the three starter sites get the same IDs on
//   every install with no list to keep. The server refuses (400) a site or
//   saved item whose ID is not this UUID.
// - A calendar link's ID is any UUID: a UUIDv5 of the link would be a hash of
//   a credential kept beside it in plain text.
// - A list item's ID is any UUID (two lines may read the same), except the
//   two starter items, whose IDs are fixed below.
//
// IDs are compared and stored in lower case (Swift's `uuidString` is upper case).

/** The namespace of every UUIDv5 the app and the server make for sync. Fixed for good: changing it changes every site and saved-item ID. */
export const SYNC_ID_NAMESPACE = "30e52bf9-b327-4203-8d86-34699adc1d77";

/** Any UUID in its usual 8-4-4-4-12 hex spelling, either case. */
export const UUID_PATTERN = /^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$/;

const hex = (bytes: Uint8Array) => [...bytes].map((byte) => byte.toString(16).padStart(2, "0")).join("");

function uuidBytes(uuid: string): Uint8Array {
  const digits = uuid.replace(/-/g, "");
  const bytes = new Uint8Array(16);
  for (let i = 0; i < 16; i++) bytes[i] = parseInt(digits.slice(i * 2, i * 2 + 2), 16);
  return bytes;
}

/** The UUIDv5 of `name` (its UTF-8 bytes) in `namespace`, lower case. */
export async function uuidV5(name: string, namespace: string = SYNC_ID_NAMESPACE): Promise<string> {
  const nameBytes = new TextEncoder().encode(name);
  const input = new Uint8Array(16 + nameBytes.length);
  input.set(uuidBytes(namespace), 0);
  input.set(nameBytes, 16);
  const digest = new Uint8Array(await crypto.subtle.digest("SHA-1", input)).slice(0, 16);
  digest[6] = (digest[6]! & 0x0f) | 0x50;
  digest[8] = (digest[8]! & 0x3f) | 0x80;
  const text = hex(digest);
  return `${text.slice(0, 8)}-${text.slice(8, 12)}-${text.slice(12, 16)}-${text.slice(16, 20)}-${text.slice(20)}`;
}

/**
 * The fixed IDs of the two starter list items (plan
 * plans/2026-11-24-account-and-subscription.md phase A item 5), which every
 * fresh install seeds: the UUIDv5 of `starter-list-item:do:Go outside` and
 * `starter-list-item:get:Concert tickets`. test/sync.test.ts checks these
 * values against uuidV5.
 */
export const STARTER_LIST_ITEM_IDS = {
  goOutside: "bf5c04cb-06dd-55d8-9ea4-8d5a5d696974",
  concertTickets: "91928e8f-224c-5416-8417-78246ee4e83f",
} as const;

/**
 * The three starter sites' IDs, for reference only (they are simply the
 * UUIDv5 of each page address; test/sync.test.ts checks them):
 * Hacker News `https://news.ycombinator.com/`, Wired Science
 * `https://www.wired.com/category/science/`, Ars Technica Space
 * `https://arstechnica.com/space/`.
 */
export const STARTER_SITE_IDS = {
  hackerNews: "33135569-f738-51e2-ad02-13d7d404c7da",
  wiredScience: "2a34b5b7-d298-5506-ba16-0e8c2ae5e55d",
  arsTechnicaSpace: "a0aed3e8-4a56-5709-a7ec-18e86bd84513",
} as const;

/**
 * The `updatedAt` (and `createdAt`) a phone gives a starter row it seeded and
 * the person has not touched: 2020-09-13T12:26:40Z, before any real change.
 * Any real edit or deletion, on any phone, is later and wins, so a second
 * phone's fresh seed never undoes the person's changes. Also the earliest
 * `updatedAt` the server accepts.
 */
export const STARTER_UPDATED_AT = 1_600_000_000_000;
