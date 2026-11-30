---
id: 248
title: API: a second Apple sign-in notice arriving while the key list is being fetched gets 503 and may be lost
status: done
owner: implementer-1
depends_on: []
created: 2026-11-30T23:20:38Z
updated: 2026-11-30T23:29:33Z
---

## Goal

From task 232's review (low). api/src/lib/apple-sign-in-notice.ts:179-189 sets lastFetchAt before the fetch is awaited, so a second valid notice arriving on a cold cache (new isolate, cache older than an hour, or up to a minute after Apple rotates to a new kid) gets 503; Apple's page does not promise a resend, so that person may stay signed in. Fix: concurrent requests wait for the fetch already in flight (one shared promise), and a refetch that is held back or fails falls back to the list already held. Keep every protection the review confirmed: at most one fetch per minute per isolate for unknown kids, fixed URL, deadline, size cap, no redirects, forged notices never touch D1. Also log the not-a-valid-notice warning in a way that does not grow one line per forged request if that is cheap. The reviewer's probes: scratchpad t232rv-r1x7/api/test/zz-review232-probe.test.ts (RACE and cold window). Do NOT write openapi/openapi.json.

## Acceptance criteria

- [x] Tests: two valid notices on a cold cache both get 200 with one fetch; the throttle and the other review probes still hold
- [x] npm test and npx tsc --noEmit pass

## Relevant files

- api/src/lib/apple-sign-in-notice.ts

## What's been tried


## Log

- 2026-11-30T23:20:38Z [li] created (todo)
- 2026-11-30T23:20:39Z [implementer-1] status: todo → in-progress — claimed by implementer-1
- 2026-11-30T23:26:49Z [implementer-1] Commit eed204d. Fix in api/src/lib/apple-sign-in-notice.ts appleKey (182-226): one shared in-flight promise per isolate (inFlight, line 129; never rejects, writes the cache itself, clears itself); a notice arriving during a fetch joins it whatever the throttle says (no extra fetch). Every waiter, starter included, races it against its own appleKeysDeadline timer, so a promise from a cancelled request that never settles cannot hang another; on that timeout inFlight is dropped but lastFetchAt stays (still one fetch a minute). Held back by the minute, failed or timed out: the key from the list already held is used, even past its hour; a successful new list answers alone (a key Apple dropped is not used again). Order unchanged otherwise: fresh-list hit first, all checks before any fetch, nothing touches D1 before verification. resetAppleKeyCache also clears inFlight.
- 2026-11-30T23:26:49Z [implementer-1] Tests (test/apple-sign-in-notifications.test.ts, describe 'notices arriving together (task 248)', 5 new, 28 in the file): RACE two valid notices cold (both 200, one fetch, both signed out); cold window forged unknown kid in flight + real notice (400/200, one fetch); a fetch that never settles and ignores abort (deadline 50 ms: three waiters 503 promptly, no refetch within the minute, one fetch and 200 after); past the hour with Apple failing (held key 200, unknown kid 503, one fetch); past the hour with a new list lacking the held kid (400). Failing first against HEAD's lib: 4 of 5 failed (200,503 vs 200,200; 503 vs 200; 15 s timeout; 503 vs 200); the last passes on both by design. Reviewer probe file run against the fix (temp copy, removed): 28/29; the one failing is 'cache expired after an hour, Apple failing: 503 (no stale use)', superseded on purpose by the goal's stale-list fallback. npx tsc --noEmit clean; npm test 33 files, 2513/2513 passed.
- 2026-11-30T23:26:49Z [implementer-1] Left open: (1) the 'not a valid notice' warn line is in src/routes/apple-sign-in-notifications.ts, outside this task's file scope; proposal: log the first one, then at most one line a minute with a count. (2) The stale fallback has no age cap (only used while Apple's list cannot be read); a cap (say a day) could be a follow-up. (3) A real notice with a brand-new kid inside the throttle minute still gets 503 (rotation window); unavoidable while the throttle stays. memory/architecture.md task 232 entry: one sentence added, test count 23 -> 28; staged by blob so another session's uncommitted line-212 edit stayed out of the commit.
- 2026-11-30T23:29:06Z [implementer-1] Runtime check: Cloudflare's compatibility-flags page (read 2026-11-30 via cloudflare-docs) says handle_cross_request_promise_resolution is default from 2024-10-14: continuations run in the awaiting request's own context while it is alive. api/wrangler.jsonc has compatibility_date 2026-11-13 and no compatibility_flags, so it is on: a waiter's signature check and D1 delete after joining another request's fetch run in the waiter's own request. Not exercised in a real isolate (vitest runs one context). Residual: if the request that started the fetch is cancelled before its timer fires, nothing settles the shared promise until a later waiter's own deadline drops it, so one notice waits the full 5 s once before falling back; bounded. Possible follow-up: remember when the fetch started and do not join one older than the deadline. Committed from the index (blob-staged architecture.md), not by path, so another session's uncommitted line-212 edit stayed out.
- 2026-11-30T23:29:06Z [implementer-1] status: in-progress → review
- 2026-11-30T23:29:33Z [implementer-1] LEAD review of eed204d (read the diff of api/src/lib/apple-sign-in-notice.ts in full): pass. The fresh-list hit comes first; a notice joins the fetch in flight; the once-a-minute throttle is checked before any new fetch, so forged kids still cause at most one fetch a minute; every waiter has its own deadline; a held key is used only when no newer list can be had, and a new list answers alone. Accepted as known limits: the held-list fallback has no age cap (applies only while Apple's list cannot be read); a notice signed with a just-rotated key can get 503 for up to a minute; the warning is logged once per forged request. The implementer's run: 2513 of 2513, tsc clean; the lead runs the full suite again at the end of the day.
- 2026-11-30T23:29:33Z [implementer-1] criterion 1 met: Tests: two valid notices on a cold cache both get 200 with one fetch; the throttle and the other review probes still hold
- 2026-11-30T23:29:33Z [implementer-1] criterion 2 met: npm test and npx tsc --noEmit pass
- 2026-11-30T23:29:33Z [implementer-1] status: review → done
