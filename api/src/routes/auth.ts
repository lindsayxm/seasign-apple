// The only way into Better Auth (task 13 rework, after the security review).
// Better Auth serves dozens of endpoints under /api/auth; the phone needs
// three, so only these reach it and everything else under /api/auth is a 404:
//
//   POST /api/auth/sign-in/social   { provider: "apple", idToken: { token, nonce? } }
//   GET  /api/auth/get-session      Authorization: Bearer <set-auth-token>
//   POST /api/auth/sign-out         Authorization: Bearer <set-auth-token>
//
// A sign-in without an ID token never reaches Better Auth, whose redirect flow
// would write a state row before failing. The body Better Auth sees is rebuilt
// from the provider, the token and the nonce alone, so nothing else the client
// sends (callbackURL, additionalData, tokens, a user name) gets in.
//
// Only Authorization, Content-Type and User-Agent are passed in, so a cookie
// never authenticates and never brings in Better Auth's origin check, and
// Set-Cookie is taken off every answer: the bearer token in `set-auth-token`
// is the one credential. The rate limit (RATE_LIMIT_AUTH) and the 64 KB body
// cap run before this, in src/app.ts.
//
// Each Apple identity token signs in once (task 226): after Better Auth has
// verified it, its hash is recorded, and a second sign-in with the same token
// is 401 `token_used`: refused before Better Auth runs when the mark is
// already there, or, for the loser of two simultaneous uses, with its new
// session removed. A phone that lost the answer to a successful sign-in must
// ask Apple for a new token.
//
// Not in the OpenAPI spec: these are Better Auth's own endpoints.
import { Hono, type Context } from "hono";
import { z } from "zod";
import { createAuth, recordAppleEmail } from "../auth.ts";
import { AUTH_UNAVAILABLE } from "../lib/session.ts";

type Env = { Bindings: CloudflareBindings };

/** The fixed answer for anything under /api/auth that is not one of the three calls. */
export const AUTH_NOT_FOUND = { error: "not_found" as const, message: "Not found" };

/** The fixed answer for a sign-in that is not an Apple ID token sent as JSON. */
export const AUTH_INVALID_REQUEST = {
  error: "invalid_request" as const,
  message: "Send a JSON body with provider \"apple\" and idToken.token, the identity token from Sign in with Apple",
};

/** Apple's identity tokens are about 1 KB; the cap only bounds what is parsed. */
const MAX_TOKEN_LENGTH = 8192;
const MAX_NONCE_LENGTH = 512;

const SignIn = z.object({
  provider: z.literal("apple"),
  idToken: z.object({
    token: z.string().min(1).max(MAX_TOKEN_LENGTH),
    nonce: z.string().min(1).max(MAX_NONCE_LENGTH).optional(),
  }),
});

const SIGN_IN = "/api/auth/sign-in/social";
const GET_SESSION = "/api/auth/get-session";
const SIGN_OUT = "/api/auth/sign-out";
type AllowedPath = typeof SIGN_IN | typeof GET_SESSION | typeof SIGN_OUT;

/** The request headers Better Auth may see. */
const PASSED_HEADERS = ["authorization", "content-type", "user-agent"] as const;

/** Better Auth stores the User-Agent with each session; only this much of it. */
export const MAX_USER_AGENT_LENGTH = 256;

function headersFor(from: Request): Headers {
  const headers = new Headers();
  for (const name of PASSED_HEADERS) {
    const value = from.headers.get(name);
    if (value === null) continue;
    headers.set(name, name === "user-agent" ? value.slice(0, MAX_USER_AGENT_LENGTH) : value);
  }
  return headers;
}

/** Hands a rebuilt request to Better Auth and takes Set-Cookie off its answer. */
async function toBetterAuth(c: Context<Env>, init: { path: AllowedPath; method: "GET" | "POST"; body?: string }): Promise<Response> {
  const auth = createAuth(c.env);
  if (!auth) return c.json(AUTH_UNAVAILABLE, 503);
  const headers = headersFor(c.req.raw);
  if (init.body === undefined) headers.delete("content-type");
  else headers.set("content-type", "application/json");
  // The address Better Auth routes on is this origin plus a fixed path: the
  // caller's own spelling of the path and any query string never reach it.
  const url = new URL(init.path, c.req.url).toString();
  const answer = await auth.handler(new Request(url, { method: init.method, headers, body: init.body }));
  const response = new Response(answer.body, answer);
  response.headers.delete("set-cookie");
  return response;
}

export const authRoutes = new Hono<Env>();

authRoutes.post(SIGN_IN, async (c) => {
  const invalid = () => c.json(AUTH_INVALID_REQUEST, 400);
  if (!/^application\/json\b/i.test(c.req.header("content-type") ?? "")) return invalid();
  let parsed: z.infer<typeof SignIn>;
  try {
    const result = SignIn.safeParse(JSON.parse(await c.req.text()));
    if (!result.success) return invalid();
    parsed = result.data;
  } catch {
    return invalid();
  }
  const { token, nonce } = parsed.idToken;
  const mark = await usedTokenMark(token);
  // A token already used is refused before Better Auth runs, so a replay
  // writes nothing: without this, a replay after the user was deleted would
  // make the user and account again before the mark below refused it. A read
  // only; the insert after Better Auth's 200 is what makes a token single-use
  // when two requests race.
  if (await isTokenUsed(c.env.DB, mark)) return c.json(AUTH_TOKEN_USED, 401);
  const body = JSON.stringify({ provider: "apple", idToken: nonce === undefined ? { token } : { token, nonce } });
  const response = await toBetterAuth(c, { path: SIGN_IN, method: "POST", body });
  if (response.status !== 200) return response;
  // A 200 means Better Auth verified this token in this request and made a
  // session. The token now counts as used; if it already was, or that cannot
  // be recorded, the new session is removed and never handed out.
  const used = await useIdentityToken(c.env.DB, mark);
  if (used !== "first") {
    await removeSession(c.env.DB, response);
    return used === "again" ? c.json(AUTH_TOKEN_USED, 401) : c.json(AUTH_SIGN_IN_FAILED, 500);
  }
  await recordAppleEmail(c.env.DB, token);
  return response;
});

/** The fixed answer for an identity token that has already signed in once. */
export const AUTH_TOKEN_USED = { error: "token_used" as const, message: "This sign-in was already used; sign in with Apple again" };

/** The fixed answer when a verified sign-in could not be recorded (a D1 error); trying again may work. */
export const AUTH_SIGN_IN_FAILED = { error: "internal_error" as const, message: "Could not finish signing in; try again" };

/** The `verification.identifier` of the rows that mark identity tokens as used. */
export const USED_TOKEN_IDENTIFIER = "apple-id-token-used";

/**
 * How long a used token is remembered: longer than Better Auth accepts one
 * (`iat` at most 1 hour old, 30 s of clock skew each way), so a remembered
 * token has always stopped verifying before its row is cleared.
 */
export const USED_TOKEN_MEMORY_MS = 65 * 60 * 1000;

/** The `verification.id` that marks this identity token as used: see useIdentityToken. */
async function usedTokenMark(token: string): Promise<string> {
  const dot = token.lastIndexOf(".");
  const signedPart = dot === -1 ? token : token.slice(0, dot);
  const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(signedPart)));
  return `${USED_TOKEN_IDENTIFIER}:${[...digest].map((byte) => byte.toString(16).padStart(2, "0")).join("")}`;
}

/**
 * Whether this token's mark exists (task 226 rework). An expired mark can
 * only belong to a token Better Auth no longer accepts, so it counts too.
 * On a D1 error it answers false and the sign-in goes on: this read only
 * spares a replay from writing rows, while what keeps a token single-use is
 * the insert after Better Auth's 200 (useIdentityToken), which fails closed.
 * It runs before the token is verified, so it must not turn every sign-in
 * into a 500 while D1 has trouble that Better Auth's own reads may not meet.
 */
async function isTokenUsed(db: D1Database, id: string): Promise<boolean> {
  try {
    return (await db.prepare("SELECT 1 FROM verification WHERE id = ?1").bind(id).first()) !== null;
  } catch {
    console.error("auth: could not check for a used identity token; sign-in goes on");
    return false;
  }
}

/**
 * Marks a verified identity token as used (task 226): Apple's token is good
 * for an hour, and without this anyone holding a copy could make new
 * sessions with it until then. The row's primary key is the SHA-256 of the
 * token's signed part (header.payload, everything before the last dot): the
 * signature covers exactly those bytes, so they cannot be varied, while the
 * signature's own spelling might be (base64url decoders can be lenient about
 * padding and spare bits). The insert either adds the row (the first use) or
 * changes nothing (a replay), in one statement; two simultaneous uses of one
 * token cannot both win.
 * Rows go in Better Auth's `verification` table, which the ID-token sign-in
 * does not otherwise use; expired ones are cleared in the same batch.
 * Called only after a 200, so a sign-in that failed for another reason (a
 * race or a D1 error, which the phone retries once) leaves its token usable.
 */
async function useIdentityToken(db: D1Database, id: string): Promise<"first" | "again" | "failed"> {
  const now = Date.now();
  try {
    const [, inserted] = await db.batch([
      db.prepare("DELETE FROM verification WHERE identifier = ?1 AND expires_at < ?2").bind(USED_TOKEN_IDENTIFIER, now),
      db
        .prepare("INSERT INTO verification (id, identifier, value, expires_at, created_at, updated_at) VALUES (?1, ?2, '', ?3, ?4, ?4) ON CONFLICT (id) DO NOTHING")
        .bind(id, USED_TOKEN_IDENTIFIER, now + USED_TOKEN_MEMORY_MS, now),
    ]);
    return inserted!.meta.changes === 1 ? "first" : "again";
  } catch {
    console.error("auth: could not record a used identity token; sign-in refused");
    return "failed";
  }
}

/**
 * Deletes the session a refused sign-in made, found by the bare token in
 * Better Auth's answer. If that fails the row is harmless: the phone never
 * got the signed token, and the bare one is refused as a bearer.
 */
async function removeSession(db: D1Database, response: Response): Promise<void> {
  try {
    const { token } = (await response.json()) as { token?: unknown };
    if (typeof token === "string" && token) await db.prepare("DELETE FROM session WHERE token = ?1").bind(token).run();
  } catch {
    console.error("auth: could not remove the session of a refused sign-in");
  }
}

authRoutes.get(GET_SESSION, (c) => toBetterAuth(c, { path: GET_SESSION, method: "GET" }));

authRoutes.post(SIGN_OUT, (c) => toBetterAuth(c, { path: SIGN_OUT, method: "POST", body: "{}" }));

authRoutes.all("/api/auth", (c) => c.json(AUTH_NOT_FOUND, 404));
authRoutes.all("/api/auth/*", (c) => c.json(AUTH_NOT_FOUND, 404));
