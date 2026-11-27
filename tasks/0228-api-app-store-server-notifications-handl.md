---
id: 228
title: API: App Store Server Notifications handler and the re-check with Apple
status: in-progress
owner: implementer-1
depends_on: []
created: 2026-11-27T16:40:41Z
updated: 2026-11-27T17:31:06Z
---

## Goal

Read plans/2026-11-27-two-tiers-and-own-ai-key.md, memory/decisions/2026-11-27-user-decisions.md and memory/decisions/2026-11-24-subscription-gate-and-ai-lapse-rule.md (the HARD RULE) first. An open endpoint POST /v1/apple/notifications for App Store Server Notifications V2. The notification's content is never trusted: decode the payload only to read the original transaction ID; if that ID is already in entitlements, ask Apple for the current status (the client of the previous task) and record the answer; an unknown ID is answered 200 and dropped, and Apple is NOT called for it. Body cap, rate limit, fixed answers; a D1 or Apple failure answers 5xx so Apple retries. Also a function refreshFromApple(db, userId) that re-asks Apple for the account's rows, for use by discover when a record was last confirmed more than an hour ago, and for an expired row before a paid route refuses (a lost renewal notification must not lock out a payer, and a lost refund must not extend access).

## Acceptance criteria

- [ ] Tests: renewal, expiry, refund, upgrade notifications each end in Apple's answer being recorded; forged content changes nothing; unknown ID makes no call to Apple; oversize body refused; Apple failure answers 5xx and writes nothing
- [ ] npm test and npx tsc --noEmit pass; spec and Swift client regenerated if the spec changed

## Relevant files

- api/src/lib/entitlements.ts
- api/src/lib/appstore.ts
- api/src/routes/apple-notifications.ts
- api/test

## What's been tried


## Log

- 2026-11-27T16:40:41Z [lead] created (todo)
- 2026-11-27T16:41:19Z [lead] depends on: none → #227
- 2026-11-27T17:05:38Z [lead] Lead, from task 227's report: (1) the hourly re-check needs a 'last confirmed with Apple' time. updated_at moves only when a write lands, so an identical answer never advances it: add a confirmed_at column (new migration) set on every successful answer from Apple for that row, and make refreshFromApple and the link route set it. (2) An upgrade may arrive as a second original transaction ID with the old one marked isUpgraded: when refreshing an account's rows, a row Apple now reports as upgraded or not active must be recorded as such, so an old base row does not stay active. (3) Task 227 is being reviewed while you work in the same files; its findings will be sent to you to apply.
- 2026-11-27T17:05:43Z [lead] depends on: #227 → none
- 2026-11-27T17:05:43Z [implementer-1] status: todo → in-progress — claimed by implementer-1
- 2026-11-27T17:05:43Z [lead] Lead: the dependency on task 227 was removed so this could be claimed while 227 is in review (its code is committed: a54a3e4, 8201c54). The review's findings for 227 will be applied by this task's implementer.
- 2026-11-27T17:15:51Z [lead] Lead, from task 229 (Xcode StoreKit test environment, both runtimes): an upgrade from base to ai keeps the base purchase's original transaction ID, marks the base transaction isUpgraded, and the upgrade's transaction carries its OWN new appAccountToken, not the first purchase's. Real App Store behaviour is still unverified.
- 2026-11-27T17:19:02Z [lead] Lead, from task 227's review (passed; three small additions for this task): (1) appstore.ts readItem: signedAt is the later of the transaction's and the renewal info's signedDate, so a self-contradicting answer (status active, the pre-revocation transaction, later renewal info) overwrote a stored revocation in the reviewer's test. Make it fail closed: an answer whose transaction carries a revocation, or whose parts disagree, must never be recorded as active over a stored revocation. (2) A per-user limit on the link route and on re-checks as well as the per-IP one, so many IPs under free accounts cannot use up the In-App Purchase key's quota at Apple. (3) isUpgraded that is present and not boolean false is treated as upgraded (the string 'true' was linked).
- 2026-11-27T17:27:43Z [lead] Lead, from task 226: when you commit api/src/db/schema.ts, replace the header comment line about the verification table with: // - verification: holds only the marks of used Apple identity tokens (id `apple-id-token-used:<SHA-256>`, 65 minutes; task 226, src/routes/auth.ts).
- 2026-11-27T17:27:48Z [implementer-1] Apple pages read in sosumi 2026-11-27: responseBodyV2 {signedPayload}; responseBodyV2DecodedPayload {notificationType, subtype, data|summary|appData|externalPurchaseToken|unclaimInfo, version, signedDate, notificationUUID}; data {appAppleId, bundleId, bundleVersion, environment, signedTransactionInfo, signedRenewalInfo, status}; the original transaction ID is inside the decoded signedTransactionInfo (and renewal info), not at the top. Responding: 200-206 success; 'Send HTTP 50x or 40x to have the App Store retry'; V2 retries 5 times at 1, 12, 24, 48, 72 h after the previous attempt, production only (sandbox sends once). Upgrade: DID_CHANGE_RENEWAL_PREF/UPGRADE, takes effect immediately. Rate limits: Get All Subscription Statuses 50/s per app in production, sandbox 10% of that, enforced hourly; 429 RateLimitExceededError with Retry-After.
- 2026-11-27T17:27:48Z [implementer-1] Built (commit 3ba193a): POST /v1/apple/notifications (src/routes/apple-notifications.ts, plain Hono route, not in the spec): per-IP limit appleNotify 600/60 s; 64 KB cap (400); missing App Store secrets 503 for every request; no readable ID (bad JSON, TEST, summary, bad JWS, non-digit ID) 200 with no D1 or Apple use; per-ID limit 5/60 s keyed otid:<id> for every readable ID before D1 (429, same for linked and unknown); owner lookup by primary key; not linked 200, no Apple call; global budget 300/60 s before a real call (503); then refreshFromApple for that row; anything not confirmed 503 with nothing written. Same 200 {received:true} body for success, unknown and unreadable. src/lib/apple-recheck.ts: refreshFromApple(db, config, userId, now, {confirmedBefore, originalTransactionId, limiter}), update-only via recordRecheckedSubscription (never inserts; unlinked subscriptions in Apple's answer are never linked), isUpgraded stored as 'upgraded' (RECORDED_STATES, not in the spec's ENTITLEMENT_STATES), asks the row's own environment host only, one answer covers every own row it lists, max 5 lookups, never throws, 'refreshed' only when every row asked was confirmed. confirmed_at column (migration 0004, applied locally only) set on every answer incl. stale ones, by the link route too. #227 review fixes: per-account limit RATE_LIMIT_APPLE_USER 5/60 s on the link route (429) and via limiter option on session re-checks; isUpgraded present and not false = upgraded; a transaction with a revocationDate is stored as revoked; facts without a revocation replace a stored revocation only when the transaction's own signedDate is later (transactionSignedAt), which fixes the reviewer's case while a renewal-info-only billing recovery still reopens a non-revoked row.
- 2026-11-27T17:27:48Z [implementer-1] Verified: npx tsc --noEmit exit 0. npm test: 'check-identity: bundle ID technology.artisan.seasign matches', 'Test Files 26 passed (26)', 'Tests 2302 passed (2302)'. test/apple-notifications.test.ts 78 tests: renewal, lost renewal, expiry, billing retry, refund, upgrade same ID, upgrade second ID (old row upgraded, new not inserted), notification naming the unlinked new ID (no call), other own rows updated, other account's row untouched, identical answer moves only confirmed_at, sandbox row asks sandbox only; forged both directions (forged active/AI vs Apple expired; forged refund vs Apple active; forged product/env/revocation ignored); unknown ID: zero Apple calls and identical status/headers/body to a linked success; 9 unreadable bodies with a DB that throws on use; oversize 400; 8 Apple failures + timeout: 503, rows deep-equal before; missing secrets 503 for all; D1 read/write failures 503; limit tests; refreshFromApple cases; the reviewer's case via notification and via the link route; isUpgraded true/'true'/1/'false'/null/{}; per-account limit. Every test asserts no transaction ID, user ID, token, key ID, issuer ID, PEM fragment or JWT in any log line. Spec: only the link route's 429 description changed ('or from this account'); openapi.json regenerated.
- 2026-11-27T17:31:06Z [lead] Lead, from task 226's re-review: the spec's description of the 503 auth_unavailable code on the session routes ('Accounts are not set up') should also cover 'the session could not be checked, try again'. Fix the description in subscription.ts (and your new routes) when you next regenerate the spec.
