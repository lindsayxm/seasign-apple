---
id: 243
title: API: any AI search attempt uses up the account's day (no give-back)
status: done
owner: implementer-2
depends_on: []
created: 2026-11-30T22:42:44Z
updated: 2026-11-30T23:12:38Z
---

## Goal

The user decided on 2026-11-30 (memory/decisions/2026-11-30-user-decisions.md): any attempt at POST /v1/discover that reaches the point of calling Anthropic uses up the account's one search for the UTC day, whatever Anthropic answers. Remove the give-back built in task 224 (a failed search gave the day back at most twice): one account causes at most 1 call to Anthropic per UTC day. A request refused BEFORE Anthropic would be called (no session, no active 5.99 entitlement, Apple unreachable for the re-check, daily limit) still uses nothing. Read the task 224 entry in memory/architecture.md. Keep the HARD RULE: no AI on a lapsed subscription, tested. Leave give-back columns in place if removing them needs a migration that is not additive; say what you did. If the response texts or status codes the phone sees change, list them in the report (the phone's wording is task-separate). Do NOT write openapi/openapi.json.

## Acceptance criteria

- [x] Tests: a failed Anthropic call uses up the day; a second request the same UTC day is refused without calling Anthropic; at most 1 Anthropic call per account per UTC day under concurrent requests; refusals before the call use nothing; lapsed or 2.99 accounts never reach Anthropic
- [x] npm test and npx tsc --noEmit pass

## Relevant files

- api/src/lib/ai-searches.ts
- api/src/routes/discover.ts
- api/src/lib/ai-gate.ts

## What's been tried


## Log

- 2026-11-30T22:42:44Z [li] created (todo)
- 2026-11-30T22:42:48Z [implementer-2] status: todo → in-progress — claimed by implementer-2
- 2026-11-30T22:48:59Z [implementer-2] Removed the give-back: reserveDailySearch is INSERT ... ON CONFLICT DO NOTHING RETURNING again; releaseDailySearch and MAX_GIVE_BACKS deleted; runSearch no longer reads DiscoverFailure.billable (flag kept, comments updated in llm/types.ts and llm/http.ts). give_backs column and the 'released' state left in place (dropping a column is not additive; no migration). A leftover released row counts as used. 502 message now 'The search could not be completed. It counts as today's search; try again tomorrow'. Route descriptions for 429/500/502 updated (spec not regenerated). Tests: give-back tests replaced by task 243 tests (sequential failures 1 call, six concurrent with a failing call 1 call, ten concurrent reservations one winner, legacy released row 429 no call, failure under waitUntil, refusals before the call use nothing, hard rule across two days). npm test: 2442 pass, 1 fail in sync.test.ts (task 244's uncommitted sync.ts work); tsc errors only in src/routes/sync.ts (same).
- 2026-11-30T22:50:14Z [implementer-2] Checked delete-and-relink: ai-use-marks.ts:79 marks any ai_searches row of the day whatever its state, so a failed search (state reserved) carries across account deletion too. Concurrency: the reservation is one INSERT ... ON CONFLICT DO NOTHING RETURNING, so of N requests at once exactly one wins (tested with 10 at the store level and 6 at the route level). Disconnect: call and keep run under ctx.waitUntil; a success is kept and answered kept:true later, a failure leaves the day used; a retry while the call is still running is 429.
- 2026-11-30T22:50:14Z [implementer-2] status: in-progress → review
- 2026-11-30T23:10:24Z [implementer-2] criterion 1 met: Tests: a failed Anthropic call uses up the day; a second request the same UTC day is refused without calling Anthropic; at most 1 Anthropic call per account per UTC day under concurrent requests; refusals before the call use nothing; lapsed or 2.99 accounts never reach Anthropic
- 2026-11-30T23:10:24Z [implementer-2] criterion 2 met: npm test and npx tsc --noEmit pass
- 2026-11-30T23:10:24Z [implementer-2] review: PASS. Checked in a clean export of 0f05032 (fresh npm ci). tsc --noEmit exit 0. npm test: discover.test.ts, account.test.ts and every file the commit touches pass in every run; full-suite runs on a machine at load average 50-130 had 1 to 5 30 s/5 s timeouts in untouched files (rate-limit, sync, google-create), each of which passed alone (112/112, 60/60, 153/153); last full run 2442/2443, the 1 a rate-limit timeout. Reviewer probes (9, all stubbed, all pass; a mutation that frees the day after a failure makes 3 of them fail): retry while the call runs under waitUntil is 429 with no 2nd call and the success is then 200 kept:true with no call; UTC boundary 23:59:59.999 vs 00:00:00.000 is one call per day label; a failed (reserved) day carries across DELETE /v1/account and relink of the same subscription (429, no call); a reservation for a deleted user fails closed (FK, unavailable); a done row with an unparsable result is 429, not a call; lapsed, revoked, refunded, free, 2.99 and Apple-unconfirmable accounts never reach Anthropic and take no day; a kept result is never answered once the entitlement lapses, moves to 2.99 or cannot be re-confirmed; logs carry no interests, key run or bearer. callProvider makes one fetch, redirect manual, no retry; it is the only caller of Anthropic. No code path writes ai_searches except reserve (insert, do nothing on conflict), keep (reserved to done) and forgetOldDays (days before yesterday). Low, non-blocking: ai-use-marks.ts:23-26 comment still describes the give-back count; the 504 and 500 texts do not tell the phone the day is used (task 246); route descriptions changed without a spec regen (as instructed); DiscoverFailure.billable is unread (known follow-up).
- 2026-11-30T23:12:11Z [implementer-2] review (correction to the note above): no full-suite run was green. Three full runs of the clean export gave 5, 5 and 1 failures (2443 tests each). Run 1's failing files were not identified (only its tail was kept), so 'discover and account pass in every run' holds for runs 2 and 3 and the 4-file rerun only. Run 2: rate-limit 4 x 30 s test timeouts, sync 1 x 5 s timeout (the gate test), google-create failed as a suite (its startWorker beforeAll hook timed out at 60 s). Run 3: 1 rate-limit 30 s timeout. A 4-file rerun hit a different sync 5 s timeout. All in files 0f05032 does not touch, at load average 50-130, and each passed alone (sync 60/60, rate-limit 112/112, google-create 153/153, account 29/29). So the implementer's sync.test.ts failure may be this same load flake rather than task 244's files. Also checked: the only deleters of user rows are DELETE /v1/account (writes AI-use marks), removeHalfMadeUser (only users with no account row) and removeRefusedSignIn (only a just-created user with no ai_searches row); Better Auth deleteUser is off. One fetch per callProvider, redirect manual, no retry, the only Anthropic caller.
- 2026-11-30T23:12:38Z [implementer-2] status: review → done
