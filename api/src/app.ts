import { OpenAPIHono } from "@hono/zod-openapi";
import type { MiddlewareHandler } from "hono";
import { rateLimit } from "./lib/rate-limit.ts";
import { account } from "./routes/account.ts";
import { APPLE_NOTIFICATIONS_PATH, appleNotifications } from "./routes/apple-notifications.ts";
import { APPLE_SIGN_IN_NOTIFICATIONS_PATH, appleSignInNotifications } from "./routes/apple-sign-in-notifications.ts";
import { authRoutes } from "./routes/auth.ts";
import { calendar } from "./routes/calendar.ts";
import { discover } from "./routes/discover.ts";
import { feed } from "./routes/feed.ts";
import { google } from "./routes/google.ts";
import { googleCreate } from "./routes/google-create.ts";
import { NOTIFY_PATH, googlePush } from "./routes/google-push.ts";
import { health } from "./routes/health.ts";
import { listen } from "./routes/listen.ts";
import { sites } from "./routes/sites.ts";
import { sky } from "./routes/sky.ts";
import { subscription } from "./routes/subscription.ts";
import { sync } from "./routes/sync.ts";

// The app is built here, free of runtime-only imports, so that
// scripts/openapi.ts can load it in Node to write the spec.
export const app = new OpenAPIHono<{ Bindings: CloudflareBindings }>();

// Every answer of the Google routes, the limiter's and the body limit's
// included, says not to cache it: it is read with the user's token and is
// meant to be fresh. Registered first so that it wraps all of them.
const noStore: MiddlewareHandler = async (c, next) => {
  await next();
  c.res.headers.set("Cache-Control", "no-store");
};
app.use("/v1/google/*", noStore);
// The same for Better Auth's answers, which carry session tokens (task 13).
app.use("/api/auth/*", noStore);
// And for the subscription routes (task 227): per-account answers.
app.use("/v1/subscription/*", noStore);
// And for the sync routes (task 222): one account's data, calendar links included.
app.use("/v1/sync/*", noStore);
// And for account deletion (task 223).
app.use("/v1/account", noStore);

// Per-client-IP limits on the open routes (src/lib/rate-limit.ts). They are
// registered first so that a refused request costs no body read, no outbound
// fetch and no KV access. /v1/health is not limited.
app.use("/v1/sky", rateLimit("sky"));
app.use("/v1/calendar/events", rateLimit("calendar"));
app.use("/v1/sites/resolve", rateLimit("resolve"));
app.use("/v1/feed", rateLimit("feed"));
// Listen (task 249): the same groups as the site routes they mirror, so a
// person's resolves and feeds of both kinds share one allowance per address.
app.use("/v1/listen/resolve", rateLimit("resolve"));
app.use("/v1/listen/feed", rateLimit("feed"));
app.use("/v1/discover", rateLimit("discover"));
// Google's webhook has its own, much higher limit: its callers are Google's
// servers, which many channels share (see RATE_LIMITS.notify).
const googleLimit = rateLimit("google");
const notifyLimit = rateLimit("notify");
app.use("/v1/google/*", (c, next) => (c.req.path === NOTIFY_PATH ? notifyLimit(c, next) : googleLimit(c, next)));
// Better Auth's endpoints (task 13): sign-in costs a fetch of Apple's keys and
// D1 writes, so it is limited per client like the open /v1 routes.
app.use("/api/auth/*", rateLimit("auth"));
// Linking a subscription costs a call to Apple and D1 writes (task 227).
app.use("/v1/subscription/*", rateLimit("subscription"));
// Sync (task 222): D1 reads and writes for one account per request.
app.use("/v1/sync/*", rateLimit("sync"));
// Account deletion (task 223): a D1 batch and up to two calls to Apple.
app.use("/v1/account", rateLimit("account"));
// App Store Server Notifications (task 228): Apple's servers, shared by every
// subscription, so a much higher per-address limit (see RATE_LIMITS.appleNotify).
app.use(APPLE_NOTIFICATIONS_PATH, rateLimit("appleNotify"));
// Sign in with Apple notifications (task 232): also Apple's servers; the same limiter and count.
app.use(APPLE_SIGN_IN_NOTIFICATIONS_PATH, rateLimit("appleNotify"));

/**
 * The largest request body any route reads. The biggest honest one is a
 * `/v1/feed` request of 50 sites, about 10 KB with ordinary addresses.
 */
export const MAX_BODY_BYTES = 64 * 1024;

// Before any route parses JSON, the body is read here, counting bytes as they
// come, and refused as soon as it passes the limit, so at most the limit is
// ever held; the routes then read the counted copy. Content-Length is only
// used to refuse early: a request whose header says less than it sends is
// still counted (Hono's `bodyLimit` trusts the header when there is one).
// The answer has the same shape as every route's own 400. It covers
// /api/auth/* too (task 13).
const limitBody: MiddlewareHandler<{ Bindings: CloudflareBindings }> = async (c, next) => {
  const body = c.req.raw.body;
  if (!body) return next();
  const tooLarge = () => c.json({ error: "invalid_request" as const, message: "The request body is too large" }, 400);
  const declared = Number(c.req.header("content-length"));
  if (Number.isFinite(declared) && declared > MAX_BODY_BYTES) {
    await body.cancel().catch(() => {});
    return tooLarge();
  }
  const reader = body.getReader();
  const buffer = new Uint8Array(MAX_BODY_BYTES);
  let size = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    if (size + value.byteLength > MAX_BODY_BYTES) {
      await reader.cancel().catch(() => {});
      return tooLarge();
    }
    buffer.set(value, size);
    size += value.byteLength;
  }
  // The header may have been wrong; the copy carries the size that was read.
  const headers = new Headers(c.req.raw.headers);
  headers.set("content-length", String(size));
  c.req.raw = new Request(c.req.raw, { body: buffer.slice(0, size), headers });
  return next();
};
app.use("/v1/*", limitBody);
app.use("/api/auth/*", limitBody);

// Better Auth (task 13): only sign-in with an Apple ID token, get-session and
// sign-out get through (src/routes/auth.ts). Not in the OpenAPI spec.
app.route("/", authRoutes);

app.route("/", health);
app.route("/", sky);
app.route("/", calendar);
app.route("/", sites);
app.route("/", feed);
app.route("/", listen);
app.route("/", discover);
app.route("/", google);
app.route("/", googlePush);
app.route("/", googleCreate);
app.route("/", subscription);
app.route("/", sync);
app.route("/", account);
// Not in the OpenAPI spec: only Apple calls it.
app.route("/", appleNotifications);
app.route("/", appleSignInNotifications);

export const openAPIConfig = {
  openapi: "3.0.3",
  info: {
    title: "Seasign API",
    version: "1.0.0",
  },
};
