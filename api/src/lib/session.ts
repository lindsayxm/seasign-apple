// The one way a route learns who is signed in (task 13). Later routes that
// read or write user data (sync, entitlements, account deletion: tasks 221 to
// 225) put `requireSession` in front and scope every D1 query by
// `c.get("userId")`, never by anything the client sends.
//
// Only `Authorization: Bearer <token>` counts, the token being the
// `set-auth-token` value from sign-in. Cookies are ignored: the phone never
// sends one, and refusing them keeps the /v1 routes free of cross-site
// request forgery.
import { createMiddleware } from "hono/factory";
import { createAuth } from "../auth.ts";

/** What requireSession puts on the context. */
export type SessionVariables = { userId: string };

/** The fixed answer without a valid session. Routes behind requireSession declare it as their 401. */
export const UNAUTHORIZED = { error: "unauthorized" as const, message: "Sign in again" };

/** The fixed answer while the server has no auth secret. */
export const AUTH_UNAVAILABLE = { error: "auth_unavailable" as const, message: "Accounts are not set up on this server" };

/**
 * The fixed answer when the session could not be read (a D1 error on the
 * lookup or on the daily renewal). It keeps the `auth_unavailable` code that
 * routes already declare for 503, so the phone treats it the same way: try
 * again later, never as signed out.
 */
export const SESSION_UNAVAILABLE = { error: "auth_unavailable" as const, message: "The session could not be checked. Try again" };

// Its refusals say Cache-Control: no-store (task 226), whatever the route
// behind it sets: an answer about one caller's credentials is never cached.
// A session in use is renewed here too (90 days, at most once a day; see
// src/auth.ts), since auth.api.getSession is Better Auth's get-session.
const NO_STORE = { "cache-control": "no-store" };

/**
 * Better Auth's own "unauthorized" error, thrown by get-session when the
 * renewal finds the session deleted at the same moment (a sign-out racing
 * this request). Matched by shape, as Better Auth's isAPIError does by name.
 */
function isUnauthorizedError(error: unknown): boolean {
  return error instanceof Error && error.name === "APIError" && (error as { statusCode?: unknown }).statusCode === 401;
}

export const requireSession = createMiddleware<{ Bindings: CloudflareBindings; Variables: SessionVariables }>(async (c, next) => {
  const auth = createAuth(c.env);
  if (!auth) return c.json(AUTH_UNAVAILABLE, 503, NO_STORE);
  const authorization = c.req.header("authorization");
  if (!authorization) return c.json(UNAUTHORIZED, 401, NO_STORE);
  let found: Awaited<ReturnType<typeof auth.api.getSession>>;
  try {
    // Only the Authorization header is handed on, so no cookie can stand in for it.
    found = await auth.api.getSession({ headers: new Headers({ authorization }) });
  } catch (error) {
    // Never let the error reach Hono's default handler, which prints it:
    // Better Auth's error carries Drizzle's as its cause, and that holds the
    // failed query's parameters, the bare session token among them.
    if (isUnauthorizedError(error)) return c.json(UNAUTHORIZED, 401, NO_STORE);
    console.error("auth: could not read the session; answered 503");
    return c.json(SESSION_UNAVAILABLE, 503, NO_STORE);
  }
  if (!found) return c.json(UNAUTHORIZED, 401, NO_STORE);
  c.set("userId", found.user.id);
  await next();
});
