import { env } from "cloudflare:workers";
import { afterEach, describe, expect, it, vi } from "vitest";
import { app } from "../src/app.ts";
import { RATE_LIMITS } from "../src/lib/rate-limit.ts";
import envTypes from "../src/env.d.ts?raw";
import { signInAs } from "./apple-sign-in.ts";
import { setUpWorld, stubOutbound } from "./sync-world.ts";

setUpWorld();

// Task 256 (plans/2026-12-01-free-app-own-ai-key.md): the app is free. The
// subscription link route (task 227) and the App Store Server Notifications
// handler (task 228) are gone: their paths answer 404 to anyone, signed in or
// not, and nothing is asked of Apple. The Sign in with Apple notification
// route (task 232) stays.

const BASE = "https://api.seasign.app";

afterEach(() => {
  vi.restoreAllMocks();
});

const REMOVED: [string, string, unknown][] = [
  ["POST", "/v1/subscription/link", { transactionId: "2000000123456789", appAccountToken: "7d3c1f0a-2b4e-4c6d-8e9f-0a1b2c3d4e5f" }],
  ["GET", "/v1/subscription/link", undefined],
  ["GET", "/v1/subscription", undefined],
  ["POST", "/v1/subscription/status", {}],
  ["POST", "/v1/apple/notifications", { signedPayload: "x.y.z" }],
  ["GET", "/v1/apple/notifications", undefined],
];

describe("subscriptions are off the server (task 256)", () => {
  it("no route under /v1/subscription or the App Store notification path is mounted: 404, with or without a session, and no outbound request", async () => {
    const { bearer } = await signInAs(`apple-sub-256-${crypto.randomUUID()}`);
    const outbound = stubOutbound();
    for (const [method, path, body] of REMOVED) {
      for (const authorization of [null, `Bearer ${bearer}`]) {
        const response = await app.request(
          `${BASE}${path}`,
          {
            method,
            headers: { ...(body !== undefined ? { "content-type": "application/json" } : {}), ...(authorization ? { authorization } : {}) },
            ...(body !== undefined ? { body: JSON.stringify(body) } : {}),
          },
          env,
        );
        expect(response.status, `${method} ${path} ${authorization ? "signed in" : "anonymous"}`).toBe(404);
      }
    }
    expect(outbound.problems).toEqual([]);
  });

  it("the Sign in with Apple notification route is still mounted (a junk body is its own 400, not a 404)", async () => {
    const response = await app.request(`${BASE}/v1/apple/sign-in-notifications`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({}) }, env);
    expect(response.status).toBe(400);
    expect(await response.json()).toMatchObject({ error: "invalid_notification" });
  });

  it("no rate limit, binding or secret of the removed code is left", () => {
    expect(Object.keys(RATE_LIMITS)).not.toContain("subscription");
    expect(Object.values(RATE_LIMITS).map((limit) => limit.binding)).not.toEqual(
      expect.arrayContaining([expect.stringMatching(/RATE_LIMIT_(SUBSCRIPTION|APPLE_SUBSCRIPTION|APPLE_CHECKS|APPLE_USER)$/)]),
    );
    for (const name of ["RATE_LIMIT_SUBSCRIPTION", "RATE_LIMIT_APPLE_SUBSCRIPTION", "RATE_LIMIT_APPLE_CHECKS", "RATE_LIMIT_APPLE_USER", "APPSTORE_KEY", "APPSTORE_KEY_ID", "APPSTORE_ISSUER_ID"]) {
      expect(name in env, name).toBe(false);
    }
    // The binding types declare no In-App Purchase secret.
    expect(envTypes).not.toMatch(/APPSTORE_/);
  });
});
