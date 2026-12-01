---
id: 256
title: API: subscriptions off the server; sync and the morning refresh need only an account
status: done
owner: implementer-3
depends_on: [255]
created: 2026-12-01T14:28:30Z
updated: 2026-12-01T15:28:55Z
---

## Goal

Follow plans/2026-12-01-free-app-own-ai-key.md, API item 2. The app is free: delete the App Store Server API check, POST /v1/subscription/link, the App Store Server Notifications handler, the Apple and renewal re-checks, the entitlement check and their tests (api/src/lib/appstore.ts, apple-recheck.ts, renewal-recheck.ts, entitlements.ts, api/src/routes/subscription.ts, apple-notifications.ts, and what only they use; the user approved deleting them). Keep what other code needs (for example the ES256 signer used by APNs and Apple revocation). Sync routes need only a session (no subscription_required / entitlement_unavailable answers); per-account limits unchanged. The morning refresh selects sites followed by any account, still at most 12 sites a run, never AI. DELETE /v1/account stays with Apple revocation; it keeps deleting any entitlements rows and drops subscriptionMayRenew. Sign in with Apple notifications (task 232) stay. Database tables and migrations stay untouched (keep table definitions in schema.ts so drizzle-kit generates no drop). Remove the In-App Purchase secrets from env.d.ts, the test environment and the example environment file. Every D1 query on user data stays scoped by the session's user ID. Do NOT regenerate openapi/openapi.json: task 258 does. Starts after task 255 (same lane).

## Acceptance criteria

- [x] No route under /v1/subscription or the App Store notification path is mounted (tests: 404)
- [x] A signed-in account with no entitlement row can pull and push every sync collection; without a session sync is 401 (tests)
- [x] The morning refresh picks sites of accounts without any entitlement row, capped at 12 a run (test)
- [x] In api/: npm test passes and npx tsc --noEmit exits 0

## Relevant files

- api/src/app.ts
- api/src/routes/sync.ts
- api/src/routes/account.ts
- api/src/lib/morning-refresh.ts
- api/src/lib
- api/src/routes
- api/test

## What's been tried


## Log

- 2026-12-01T14:28:30Z [li] created (todo)
- 2026-12-01T15:04:52Z [implementer-3] status: todo → in-progress — claimed by implementer-3
- 2026-12-01T15:19:22Z [implementer-3] Deleted src/lib/{appstore,apple-recheck,renewal-recheck,entitlements}.ts, src/routes/{subscription,apple-notifications}.ts and test/{subscription,apple-notifications,entitlements}.test.ts after a search showed no other users (signEs256Jwt/pemBytes stay in apns.ts for APNs and Apple revocation). Sync gate is requireSession alone; DELETE /v1/account drops subscriptionMayRenew and the entitlements read (its pre-batch read is now one .first() statement), USER_TABLES unchanged. Morning refresh: followedSitesPage (no entitlement join, no clock arg), clearExpiredUseMarks and its scheduled call deleted. wrangler.jsonc: removed RATE_LIMIT_SUBSCRIPTION 19009, RATE_LIMIT_APPLE_SUBSCRIPTION 19011, RATE_LIMIT_APPLE_CHECKS 19012, RATE_LIMIT_APPLE_USER 19013; kept RATE_LIMIT_APPLE_NOTIFY (Sign in with Apple notifications); cron comment reworded; worker-configuration.d.ts regenerated with npm run cf-typegen (only those 4 lines and the hash changed). The three In-App Purchase secret names removed from env.d.ts and the example environment file (edited with the Edit tool).
- 2026-12-01T15:19:22Z [implementer-3] Tests: sync-world/discover-world no longer set App Store secrets or a per-user limiter; account() in sync-world writes no entitlement row; stubApple became stubOutbound (any outbound request is a problem). New test/no-subscriptions.test.ts: removed paths 404 with and without a session; SIWA route still mounted; no removed binding or secret left. sync.test.ts gate: session-only, a D1 that throws on any entitlements query still syncs, old rows of any state change nothing. Morning refresh: every account's sites (bounds test uses accounts with no row, cap 12), import test now only site-reader.ts. drizzle-kit generate: no schema changes. npx tsc --noEmit OK; npm test 35 files, 2309 tests passed.
- 2026-12-01T15:21:25Z [implementer-3] status: in-progress → review
- 2026-12-01T15:28:54Z [implementer-3] criterion 1 met: No route under /v1/subscription or the App Store notification path is mounted (tests: 404)
- 2026-12-01T15:28:54Z [implementer-3] criterion 2 met: A signed-in account with no entitlement row can pull and push every sync collection; without a session sync is 401 (tests)
- 2026-12-01T15:28:54Z [implementer-3] criterion 3 met: The morning refresh picks sites of accounts without any entitlement row, capped at 12 a run (test)
- 2026-12-01T15:28:55Z [implementer-3] criterion 4 met: In api/: npm test passes and npx tsc --noEmit exits 0
- 2026-12-01T15:28:55Z [implementer-3] review (independent reviewer, own export of 9a75e0d: 35 files, 2309 tests passed, tsc 0, drizzle-kit no schema changes): pass. Every sync statement still scoped by the session's user ID; caps, epoch, reset reasons and tombstones unchanged since a0c2639; RATE_LIMIT_APPLE_USER limited calls to Apple, never sync. Low findings moved to the follow-up task: the pre-batch read failure of DELETE /v1/account is untested; free accounts are bounded only per IP and by row caps; sync stores site addresses the refresh later refuses, which can pad a refresh run.
- 2026-12-01T15:28:55Z [implementer-3] status: review → done
