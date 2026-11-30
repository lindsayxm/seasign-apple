---
id: 232
title: API accounts: what to do with Apple's consent-revoked notices (Sign in with Apple server-to-server notifications)
status: done
owner: implementer-1
depends_on: []
created: 2026-11-27T17:06:50Z
updated: 2026-11-30T23:20:38Z
---

## Goal

From task 226 item 3. Apple can notify a server when a person stops using Sign in with Apple for the app or deletes their Apple Account. No decision covers it: the user must choose (delete the account and its data, sign the sessions out only, or ignore). Ask the user, record the answer, then build the endpoint if wanted. Revocation at account deletion is task 223 and is separate.

## Acceptance criteria

- [x] The user's decision is recorded in memory/decisions/
- [x] If an endpoint is built: tests, npm test and tsc pass

## Relevant files


## What's been tried


## Log

- 2026-11-27T17:06:50Z [lead] created (backlog)
- 2026-11-30T22:42:44Z [li] LEAD 2026-11-30: the user decided (memory/decisions/2026-11-30-user-decisions.md): a consent-revoked or account-deleted notice from Apple ends that person's sessions; data and subscription stay. Build the endpoint for Apple's Sign in with Apple server-to-server notifications: verify Apple's signed JWT (issuer, audience = the bundle ID, signature against Apple's public keys; look the format up in sosumi, do not rely on memory), find the account by the Apple subject, delete its sessions. Never trust an unverified body; fixed answers that do not reveal which accounts exist. Do NOT write openapi/openapi.json (another API task runs alongside; the spec is regenerated in a later task); if the route is registered in the OpenAPI app, say so in your report.
- 2026-11-30T22:42:44Z [li] status: backlog → todo
- 2026-11-30T22:42:48Z [implementer-1] status: todo → in-progress — claimed by implementer-1
- 2026-11-30T22:56:38Z [implementer-1] Built POST /v1/apple/sign-in-notifications (src/routes/apple-sign-in-notifications.ts, plain Hono, registered in src/app.ts, NOT in the OpenAPI spec; openapi.json untouched) and src/lib/apple-sign-in-notice.ts (RS256-only verification with Web Crypto against https://appleid.apple.com/auth/keys by kid; iss, aud = APPLE_APP_BUNDLE_ID; events read as object or JSON string). consent-revoked / account-deleted: one DELETE of sessions created before the end of iat's second, for the account whose apple account_id = the verified sub; run the same for known and unknown subs. 200 for every verified notice, 400 invalid_notification for anything not validly signed for this app, 503 when Apple's keys or D1 fail. Per-address limiter shared with appleNotify (no new binding, no migration, no secret). readCapped exported from apple-revoke.ts. Format read via sosumi 2026-11-30; console steps via developer.apple.com help page.
- 2026-11-30T22:56:38Z [implementer-1] Test choice: the cutoff is (iat+1)*1000 because iat is whole seconds and session.created_at is ms; a mutation to iat*1000 fails 5 tests. Disabling the signature check fails the forgery test.
- 2026-11-30T23:01:17Z [implementer-1] Commit bed5fc8 by path also carried another session's uncommitted edit to memory/architecture.md: the Cron morning refresh bullet (task 225) gained a task 235 sentence ('last run 16:30', 'at most 12 distinct fetchable sites ... task 235'). It appeared in the working tree after my pre-commit diff check. Not reverted (that would erase their working copy); the lead should tell its owner it is already committed under [#232].
- 2026-11-30T23:10:21Z [implementer-1] Follow-up commit b9a3ff3: Apple's key list is asked at most once a minute per isolate after a failed read too (before, a missing or stale cache skipped the throttle, so forgeries during an Apple outage each caused a fetch); test added (23 in the file). Verification: npx tsc --noEmit clean; test/apple-sign-in-notifications.test.ts 23/23. Full npm test on a clean tree: 2486 passed, 3 failed = rate-limit.test.ts 'refuses past the limit' for google, notify, appleNotify, each a 30 s timeout (machine load average 50-60 with other sessions' test runs); rate-limit.test.ts alone: 112/112. Earlier full-run failures (calendar-parse, feed, google-create, account, sync, sync-ai-settings) were timeouts or task 244's in-progress work and all pass when rerun alone with longer timeouts. No migration (highest still 0008); openapi.json not written; the route is mounted in src/app.ts but is not in the spec.
- 2026-11-30T23:10:21Z [implementer-1] status: in-progress → review
- 2026-11-30T23:17:51Z [implementer-1] criterion 1 met: The user's decision is recorded in memory/decisions/
- 2026-11-30T23:17:51Z [implementer-1] criterion 2 met: If an endpoint is built: tests, npm test and tsc pass
- 2026-11-30T23:17:51Z [implementer-1] review: PASS (both criteria verified by the reviewer). 1: decision in memory/decisions/2026-11-30-user-decisions.md line 5 (names consent-revoked only; account-deleted is covered by the lead's 2026-11-30 log entry and memory/architecture.md, not by the decision line). 2: clean export of b9a3ff3, fresh npm ci: tsc --noEmit clean; npm test 31 files, 2489/2489 passed (no timeouts this run). Reviewer probes (27, all as expected) found the verification sound: RS256 only, kid from Apple's fixed URL only (jku/x5u/jwk/x5c ignored), tampered header/claims, padding/+/whitespace/4 segments refused, wrong kty/alg/use JWKs unused, no D1 access before verification, failed fetch does not evict the kept list, empty list re-asked after a minute, 40 forged unknown kids = 1 fetch, identical answers for known/unknown sub, no sub/user ID/payload in logs, limiter key is the client IP only (an attacker cannot drain Apple's bucket). Non-blocking findings: (low) src/lib/apple-sign-in-notice.ts:179-189 lastFetchAt is set before the fetch, so a second valid notice arriving while the key list is being fetched (cold isolate, or after the hourly expiry) is answered 503 and its sign-out is lost if Apple does not retry (Apple's page does not say it does); probe RACE: first 200, second 503. An attacker can open that window once a minute per isolate with a forged unknown kid. Suggest single-flight (await the in-flight fetch) and using the stale list when a refetch is throttled or fails. (info) a non-canonical last base64url character of the signature is accepted (same bytes; harmless, no jti dedupe). (info) no maximum age on iat: a year-old genuine notice still verifies, but only ends sessions created before it. (nit) the invalid-notice warn line is logged per request. HARD RULE: diff touches no AI, entitlement or subscription code.
- 2026-11-30T23:19:59Z [implementer-1] review (correction to the race finding above): narrower than stated. With a warm list a known kid is served from it before the throttle, so an attacker's forged unknown-kid fetch does not cost real notices anything (probe 'warm window': real 200 during the attacker's in-flight fetch). A real notice is answered 503 only while a fetch is in flight on a cold isolate or after the hourly expiry (probes RACE and 'cold window': real 503), or within a minute of Apple rotating to a new kid; the window lasts as long as the fetch (up to the 5 s deadline), and the comment at apple-sign-in-notice.ts:180-182 assumes Apple resends after a 503, which Apple's page does not promise. Still low, non-blocking; single-flight plus stale-list fallback suggested. Probes: 29/29 as expected.
- 2026-11-30T23:20:38Z [implementer-1] status: review → done
