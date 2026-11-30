---
id: 248
title: API: a second Apple sign-in notice arriving while the key list is being fetched gets 503 and may be lost
status: in-progress
owner: implementer-1
depends_on: []
created: 2026-11-30T23:20:38Z
updated: 2026-11-30T23:20:39Z
---

## Goal

From task 232's review (low). api/src/lib/apple-sign-in-notice.ts:179-189 sets lastFetchAt before the fetch is awaited, so a second valid notice arriving on a cold cache (new isolate, cache older than an hour, or up to a minute after Apple rotates to a new kid) gets 503; Apple's page does not promise a resend, so that person may stay signed in. Fix: concurrent requests wait for the fetch already in flight (one shared promise), and a refetch that is held back or fails falls back to the list already held. Keep every protection the review confirmed: at most one fetch per minute per isolate for unknown kids, fixed URL, deadline, size cap, no redirects, forged notices never touch D1. Also log the not-a-valid-notice warning in a way that does not grow one line per forged request if that is cheap. The reviewer's probes: scratchpad t232rv-r1x7/api/test/zz-review232-probe.test.ts (RACE and cold window). Do NOT write openapi/openapi.json.

## Acceptance criteria

- [ ] Tests: two valid notices on a cold cache both get 200 with one fetch; the throttle and the other review probes still hold
- [ ] npm test and npx tsc --noEmit pass

## Relevant files

- api/src/lib/apple-sign-in-notice.ts

## What's been tried


## Log

- 2026-11-30T23:20:38Z [li] created (todo)
- 2026-11-30T23:20:39Z [implementer-1] status: todo → in-progress — claimed by implementer-1
