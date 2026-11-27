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
import { createAuth, noCreations, recordAppleEmail, type AuthCreations } from "../auth.ts";
import { AUTH_UNAVAILABLE, SESSION_UNAVAILABLE } from "../lib/session.ts";
import { USER_TABLES } from "./account.ts";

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

/** The fixed answer when signing out failed inside Better Auth (a D1 error); trying again may work. */
export const AUTH_SIGN_OUT_FAILED = { error: "internal_error" as const, message: "Could not sign out; try again" };

/** The step each allowed path is named by in the fixed log line. */
const STEP: Record<AllowedPath, string> = { [SIGN_IN]: "sign-in", [GET_SESSION]: "get-session", [SIGN_OUT]: "sign-out" };

/**
 * The fixed answer for a failure inside Better Auth (task 236): a thrown
 * error (onAPIError.throw in src/auth.ts) or an answer of 500 or more. The
 * sign-in's is a 500 that leaves the token unused (it is marked only after a
 * 200), so the phone's retry works; get-session's is the same 503 that
 * requireSession gives when the session cannot be read, which the phone
 * treats as try-again, never as signed out.
 */
function failedInsideBetterAuth(c: Context<Env>, path: AllowedPath): Response {
  console.error(`auth: ${STEP[path]} failed inside Better Auth`);
  if (path === SIGN_IN) return c.json(AUTH_SIGN_IN_FAILED, 500);
  if (path === GET_SESSION) return c.json(SESSION_UNAVAILABLE, 503);
  return c.json(AUTH_SIGN_OUT_FAILED, 500);
}

/** Hands a rebuilt request to Better Auth and takes Set-Cookie off its answer. */
async function toBetterAuth(c: Context<Env>, init: { path: AllowedPath; method: "GET" | "POST"; body?: string; creations?: AuthCreations }): Promise<Response> {
  const auth = createAuth(c.env, init.creations);
  if (!auth) return c.json(AUTH_UNAVAILABLE, 503);
  const headers = headersFor(c.req.raw);
  if (init.body === undefined) headers.delete("content-type");
  else headers.set("content-type", "application/json");
  // The address Better Auth routes on is this origin plus a fixed path: the
  // caller's own spelling of the path and any query string never reach it.
  const url = new URL(init.path, c.req.url).toString();
  let answer: Response;
  try {
    answer = await auth.handler(new Request(url, { method: init.method, headers, body: init.body }));
  } catch {
    // Never printed, never passed on: a D1 error from Drizzle carries the
    // query's parameters (task 236).
    return failedInsideBetterAuth(c, init.path);
  }
  if (answer.status >= 500 || (answer.status >= 300 && answer.status < 400)) {
    // Better Auth's own 500 (an APIError it made from a failure): its body is
    // not passed on either. Nor a redirect: these three JSON calls never
    // redirect, but a D1 error while looking the user up during a sign-in is
    // answered with a 302 to Better Auth's error page (link-account.mjs,
    // redirectOnError), which the allow-list serves as a 404.
    void answer.body?.cancel().catch(() => {});
    return failedInsideBetterAuth(c, init.path);
  }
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
  const creations = noCreations();
  const response = await toBetterAuth(c, { path: SIGN_IN, method: "POST", body, creations });
  if (response.status !== 200) return response;
  // A 200 means Better Auth verified this token in this request and made a
  // session. The token now counts as used; if it already was, or that cannot
  // be recorded, the new session is removed and never handed out.
  const used = await useIdentityToken(c.env.DB, mark);
  if (used === "again") {
    // A replay that got past the read above (it failed, or raced the first
    // use): also the user and account this request made, if it made them.
    await removeRefusedSignIn(c.env.DB, response, creations);
    return c.json(AUTH_TOKEN_USED, 401);
  }
  if (used === "failed") {
    // The token is still unused and the phone's retry will sign in to any
    // account this request made, so only the session goes.
    await removeSession(c.env.DB, await signInAnswer(response));
    return c.json(AUTH_SIGN_IN_FAILED, 500);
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
 * A replay that gets past it because it failed is refused at the insert, and
 * any user and account it made are removed then (removeRefusedSignIn).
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

/** The bare session token and the user ID in Better Auth's 200 to a sign-in, each null when absent. */
async function signInAnswer(response: Response): Promise<{ token: string | null; userId: string | null }> {
  try {
    const body = (await response.json()) as { token?: unknown; user?: { id?: unknown } | null };
    const token = typeof body.token === "string" && body.token ? body.token : null;
    const userId = typeof body.user?.id === "string" && body.user.id ? body.user.id : null;
    return { token, userId };
  } catch {
    return { token: null, userId: null };
  }
}

/**
 * Deletes the session a refused sign-in made, found by the bare token in
 * Better Auth's answer. If that fails the row is harmless: the phone never
 * got the signed token, and the bare one is refused as a bearer.
 */
async function removeSession(db: D1Database, answer: { token: string | null }): Promise<void> {
  if (!answer.token) return;
  try {
    await db.prepare("DELETE FROM session WHERE token = ?1").bind(answer.token).run();
  } catch {
    console.error("auth: could not remove the session of a refused sign-in");
  }
}

/** The tables, besides session and account, whose rows would mean someone has used the account. */
const DATA_TABLES = USER_TABLES.filter((table) => table !== "session" && table !== "account");

/**
 * After a replayed token was refused at the mark insert (task 234): removes
 * this request's session and, when this very request created the user and
 * its account, those too, so a replay never leaves a new account behind.
 * The gap it closes: the read before Better Auth failed (it fails open) and
 * the account had been deleted since the token's first use, so Better Auth
 * made a new user and account for that Apple ID before the insert refused.
 *
 * How it knows the user is this request's own: `creations`, filled by this
 * request's auth instance only when its own inserts of the user row and then
 * the account row succeeded (AuthCreations), and both must name the user of
 * the answer. A user that existed before this request is never in it. Not
 * used: reading whether an account for the sub existed before Better Auth
 * ran, which a concurrent first sign-in can make stale, or comparing
 * creation times, which is no proof under concurrency.
 *
 * Another request may already be signed in to that user: the same token used
 * at the same moment (the winner adopts the user this request made), or a
 * legitimate first sign-in with another token for the same Apple ID landing
 * in the gap. So, in one batch (one SQL transaction):
 *   1. this request's session is deleted;
 *   2. the user is deleted only if no session of it is left and it holds no
 *      data in any table keyed by user. A concurrent sign-in that has its
 *      session by then keeps the user; one that inserts its session after
 *      this statement fails once on the session's foreign key (D1 enforces
 *      it), never having been handed the account, and its token stays
 *      unused for the phone's retry.
 * The user's account row goes in the same statement as the user row (the
 * foreign key cascade), so no interruption can leave a user without its
 * account (task 13's invariant); a failed batch changes nothing, and then
 * only the session is removed: a stub account with no session and no data
 * is left, as it was before this fix, and the next sign-in of that Apple ID
 * uses it. Never throws.
 */
async function removeRefusedSignIn(db: D1Database, response: Response, creations: AuthCreations): Promise<void> {
  const answer = await signInAnswer(response);
  const created = creations.userId !== null && creations.userId === creations.accountUserId && creations.userId === answer.userId ? creations.userId : null;
  if (!created || !answer.token) return removeSession(db, answer);
  try {
    const noData = DATA_TABLES.map((table) => ` AND NOT EXISTS (SELECT 1 FROM ${table} WHERE ${table}.user_id = user.id)`).join("");
    await db.batch([
      db.prepare("DELETE FROM session WHERE token = ?1").bind(answer.token),
      db.prepare(`DELETE FROM user WHERE id = ?1 AND NOT EXISTS (SELECT 1 FROM session WHERE session.user_id = user.id)${noData}`).bind(created),
    ]);
  } catch {
    console.error("auth: could not remove the account a refused sign-in made");
    await removeSession(db, answer);
  }
}

authRoutes.get(GET_SESSION, (c) => toBetterAuth(c, { path: GET_SESSION, method: "GET" }));

authRoutes.post(SIGN_OUT, (c) => toBetterAuth(c, { path: SIGN_OUT, method: "POST", body: "{}" }));

authRoutes.all("/api/auth", (c) => c.json(AUTH_NOT_FOUND, 404));
authRoutes.all("/api/auth/*", (c) => c.json(AUTH_NOT_FOUND, 404));
