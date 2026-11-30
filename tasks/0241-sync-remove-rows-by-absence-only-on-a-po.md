---
id: 241
title: Sync: remove rows by absence only on a positive signal from the server (epoch or reset reason); says which article has notes too long
status: in-progress
owner: implementer-3
depends_on: []
created: 2026-11-28T02:59:54Z
updated: 2026-11-30T23:24:48Z
---

## Goal

From the second review of task 237. Today the phone guesses from sizes whether a full pull that misses rows means deleted-long-ago or server-restored. Add a server epoch in sync_state carried in the cursor (changed by a restore runbook) or a reason on the reset answer; the phone removes by absence only when tombstones were really dropped, otherwise uploads again. Until this is done a restore of the D1 database to an earlier point can remove a phone's newest rows. Also: the too-long note in Settings should name the article. Also consider indexes or batching for per-row fetches in a 1000-article pull.

## Acceptance criteria

- [ ] API and phone tests for a restore to empty and to an earlier point: no phone row is removed
- [ ] npm test, tsc and xcodebuild test on both runtimes pass

## Relevant files


## What's been tried


## Log

- 2026-11-28T02:59:54Z [li] created (backlog)
- 2026-11-30T23:05:40Z [li] LEAD 2026-11-30, from task 244's report: Zod's .max() counts code points, so the sync text caps in api/src/routes/sync.ts are looser than the UTF-16 units documented; add a .length check in the text() helper as part of this task (unless task 235 already did).
- 2026-11-30T23:12:23Z [li] LEAD 2026-11-30, from task 244's review (medium, accepted for now as consistent with calendar links): once interests are stored, a missing or changed sync encryption key makes the whole GET /v1/sync/settings a 503 (api/src/routes/sync.ts:694-707). In this task: the pull leaves out only aiInterests (or flags it) so zip, HUD and aiMode still sync; a push carrying interests may still answer 503. With tests.
- 2026-11-30T23:12:38Z [li] LEAD 2026-11-30, small API cleanups from task 243's review to do in this task if cheap: the stale give-back comment at api/src/lib/ai-use-marks.ts:23-26; the unused DiscoverFailure.billable flag and its adapter tests.
- 2026-11-30T23:24:48Z [li] status: backlog → todo
- 2026-11-30T23:24:48Z [implementer-3] status: todo → in-progress — claimed by implementer-3
