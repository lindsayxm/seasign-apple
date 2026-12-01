---
id: 256
title: API: subscriptions off the server; sync and the morning refresh need only an account
status: in-progress
owner: implementer-3
depends_on: [255]
created: 2026-12-01T14:28:30Z
updated: 2026-12-01T15:04:52Z
---

## Goal

Follow plans/2026-12-01-free-app-own-ai-key.md, API item 2. The app is free: delete the App Store Server API check, POST /v1/subscription/link, the App Store Server Notifications handler, the Apple and renewal re-checks, the entitlement check and their tests (api/src/lib/appstore.ts, apple-recheck.ts, renewal-recheck.ts, entitlements.ts, api/src/routes/subscription.ts, apple-notifications.ts, and what only they use; the user approved deleting them). Keep what other code needs (for example the ES256 signer used by APNs and Apple revocation). Sync routes need only a session (no subscription_required / entitlement_unavailable answers); per-account limits unchanged. The morning refresh selects sites followed by any account, still at most 12 sites a run, never AI. DELETE /v1/account stays with Apple revocation; it keeps deleting any entitlements rows and drops subscriptionMayRenew. Sign in with Apple notifications (task 232) stay. Database tables and migrations stay untouched (keep table definitions in schema.ts so drizzle-kit generates no drop). Remove the In-App Purchase secrets from env.d.ts, the test environment and the example environment file. Every D1 query on user data stays scoped by the session's user ID. Do NOT regenerate openapi/openapi.json: task 258 does. Starts after task 255 (same lane).

## Acceptance criteria

- [ ] No route under /v1/subscription or the App Store notification path is mounted (tests: 404)
- [ ] A signed-in account with no entitlement row can pull and push every sync collection; without a session sync is 401 (tests)
- [ ] The morning refresh picks sites of accounts without any entitlement row, capped at 12 a run (test)
- [ ] In api/: npm test passes and npx tsc --noEmit exits 0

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
