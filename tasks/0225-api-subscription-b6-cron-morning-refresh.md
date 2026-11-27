---
id: 225
title: API subscription B6: Cron morning refresh for subscribed accounts only
status: review
owner: implementer-1
depends_on: []
created: 2026-11-25T02:31:50Z
updated: 2026-11-27T19:30:25Z
---

## Goal

Read plans/2026-11-24-account-and-subscription.md (phase B), memory/decisions/2026-11-24-subscription-gate-and-ai-lapse-rule.md and memory/notes/2026-11-24-storekit-research.md first. The Cron Trigger morning refresh from the v1 plan, run only for accounts with an active entitlement; list refresh only unless the entitlement is active at that moment for AI (hard rule).

## Acceptance criteria

- [ ] Tests: an account without an active entitlement is skipped and costs no fetch
- [ ] npm test and npx tsc --noEmit pass

## Relevant files

- api/src
- api/wrangler.jsonc
- api/test

## What's been tried


## Log

- 2026-11-25T02:31:50Z [li] created (backlog)
- 2026-11-27T16:41:20Z [lead] Lead, 2026-11-27, the user's decision: the morning refresh fetches followed sites only and NEVER runs AI.
- 2026-11-27T19:08:19Z [lead] status: backlog → todo
- 2026-11-27T19:08:19Z [lead] depends on: #222 → none
- 2026-11-27T19:08:19Z [implementer-1] status: todo → in-progress — claimed by implementer-1
- 2026-11-27T19:22:38Z [implementer-1] Built src/lib/morning-refresh.ts (morningRefresh(env, nowMs), subscribedSitesPage) and a scheduled handler in src/index.ts (default export is now { fetch: app.fetch, scheduled }). Followed sites only, never AI: the module imports only entitlements.ts (the two product IDs) and site-reader.ts; no discover/ai-gate/ai-searches/appstore/renewal-recheck. Eligibility is one D1 query: DISTINCT url, mode, feed_url from sync_sites (deleted_at null) WHERE EXISTS an entitlement row that is isActive in SQL (known product, state 'active', revoked_at null, expires_at whole ms in [1e12,1e13) and > now); returns no user IDs; never asks Apple (a row active-but-expired is skipped). A parity test pins the SQL to isActive over 22 rows. Sites built as feed.ts does (checkedUrl; feed without feedUrl refused), deduped by siteCacheKey, fetched with readSite (safeFetch), stored with SITE_TTL only when cacheable: the same KV entries POST /v1/feed reads (a test shows the feed route then makes zero fetches).
- 2026-11-27T19:22:38Z [implementer-1] Cloudflare docs read 2026-11-27 (cloudflare-docs MCP). Workers limits page: Free 'Subrequests 50/request', Paid '10,000/request'; 'Each subrequest in a redirect chain counts against this limit'; 'Subrequests to internal services 1,000' on Free. CPU: 'CPU time per Cron Trigger: 10 ms' Free, '5 min (default: 30 seconds) for intervals under 1 hour / 15 min for intervals of 1 hour or more' Paid. Duration: 'Cron Trigger 15 min'. 'Number of Cron Triggers per account: 5' Free, '1,000' Paid. 'Simultaneous outgoing connections/request: 6'. D1 limits: 'Queries per Worker invocation 1000 (Workers Paid) / 50 (Free)'; Free 5 million rows read/day, 100,000 rows written/day (enforced since 2026-09-01). KV: Free '1,000 writes per day' to different keys, '100,000 reads per day', '1 per second' to the same key, 'Operations/Worker invocation 1000'. Cron Triggers page: 'Cron Triggers execute on UTC time.' Scheduled handler page: 'The runtime waits for the promise returned by the scheduled() handler to resolve (up to the 15-minute duration limit).' Vitest test APIs: createScheduledController + createExecutionContext + worker.scheduled(ctrl, env, ctx) + waitOnExecutionContext.
- 2026-11-27T19:22:38Z [implementer-1] Caps (designed to Free): 12 sites per run (safeFetch can make 4 requests per site with 3 redirects: 48 of the 50), 6 at a time, 6 s per site, 60 s fetching budget per run. One or two D1 queries per run. KV: at most 2 writes per site + 1 cursor write when it moves; 14 runs x 25 = 350 writes/day worst case of Free's 1,000 (shared with /v1/feed). The rest: fixed order (url, mode, feed_url), LIMIT 12 OFFSET cursor; cursor in KV key feed:cron:v1:offset (a number only), written before fetching so a run ended early still moves on; wraps to 0 on a short page; restarts from 0 when the list shrank below it. This round-robin stands in for oldest-refreshed-first (no refreshed-at column without a migration). Schedule: one expression '*/30 10-16 * * *' (UTC, 14 runs): the app takes US zips only and SITE_TTL is 30 min, so this keeps the cache warm 10:00-17:00 UTC = 6-9 am in ET/CT/MT/PT in standard and daylight time. On Free: selection, skipping and the cursor work, but the 10 ms CPU cap per cron invocation will end a run after about one feed parse (same reason /v1/feed needs Paid). Open product choice for the lead: the 30-min TTL means the warm window is 30 min after each run (longer TTL, stale-while-revalidate, or this denser schedule).
- 2026-11-27T19:26:49Z [implementer-1] Lead's addition (from the account-deletion review): the scheduled run also clears expired ai_search_marks rows: clearExpiredUseMarks(db, nowMs) in morning-refresh.ts, one 'DELETE FROM ai_search_marks WHERE expires_at <= ?' (the same statement as the deletion batch), after morningRefresh in the handler; skipped with an unusable clock (a wrong now could remove live marks and give a second AI search); never throws; logs 'morning-refresh: N expired use marks cleared' or 'morning-refresh: use marks not cleared'. Written in my module rather than importing ai-use-marks.ts, because that file imports ai-searches.ts and the cron module's imports stay limited to entitlements.ts and site-reader.ts (tested). Tests: expired and equal-to-now removed, later kept; bad clock removes nothing; a failing delete leaves the site refresh done.
- 2026-11-27T19:27:30Z [implementer-1] Verified: npx tsc --noEmit exit 0; npm test 'Test Files 29 passed (29)', 'Tests 2410 passed (2410)'; test/morning-refresh.test.ts 22 tests. Mutation check: loosening the expiry or state clause in the SQL fails the skip, parity and never-Apple tests. Local wrangler dev --test-scheduled: GET /cdn-cgi/local/scheduled?cron=*/30+10-16+*+*+* answered {outcome: ok}, logged 'morning-refresh: 0 sites, ...' and 'morning-refresh: 0 expired use marks cleared' (empty local D1). worker-configuration.d.ts unchanged by npm run cf-typegen (triggers add no binding). No migration, no route, spec unchanged. Not verifiable here: real CPU per run on Cloudflare (Free's 10 ms will end runs), real cron firing, KV/D1 daily counts in production.
- 2026-11-27T19:27:30Z [implementer-1] status: in-progress → review
- 2026-11-27T19:30:25Z [implementer-1] Advisor review: the mark DELETE now runs before the site refresh (a CPU kill during a parse on Free cannot be caught, so the cheap delete goes first); tests updated (order checked). wrangler.jsonc comment corrected: the cache stays warm through 10:00-17:00 UTC only with up to 12 distinct sites; with N sites each is refreshed every ceil(N/12) runs (warm 30 min of every ceil(N/12) x 30). D1 rows read: the page query sorts the whole eligible set before LIMIT, so each run reads rows in proportion to all synced sites of subscribers (14-28 queries a day, against Free's 5 million rows/day). Rerun: tsc exit 0; morning-refresh.test.ts 22 passed; full suite 2409 passed, 1 failed in test/account.test.ts (task 234's in-progress, uncommitted account.ts/account.test.ts edits by another implementer; a different account test failed on the rerun; nothing in #225 touches account).
