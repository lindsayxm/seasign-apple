---
id: 235
title: API morning refresh: follow-ups from the task 225 review
status: in-progress
owner: implementer-6
depends_on: []
created: 2026-11-27T19:42:18Z
updated: 2026-11-30T22:55:33Z
---

## Goal

From task 225's review (passed; all low). (1) morning-refresh.ts 141-142 and 233: the 12 slots of a run are filled by rows, not by sites the run can fetch; sync accepts http:// addresses and several spellings of one site, so one account with 50 junk rows delayed another account's one good site to 1 run in 5 (reviewer ran it). Fill the slots with fetchable, distinct sites only (skip rows the reader would refuse without spending a slot; one slot per cache key across the page), and consider refusing http:// in the sync routes' site address rule. (2) memory/architecture.md task 225 entry: the mark delete runs first, and the cache stays warm only with 12 or fewer distinct sites. (3) Add a test for the deferred path (the 60 s budget running out). (4) Waits on the user: Alaska and Hawaii mornings fall outside 10:00-17:00 UTC although the app takes their zip codes; and whether the 30-minute feed cache should be longer so fewer runs are needed. (5) Also from task 233: the URL patterns reach the spec with a trailing /i inside the pattern string, so they never match; and google-create.ts and sync.ts should share one hidden-character rule.

## Acceptance criteria

- [ ] Items 1 to 3 and 5 fixed with tests; item 4 recorded with the user's answer or left open
- [ ] npm test and npx tsc --noEmit pass

## Relevant files

- api/src/lib/morning-refresh.ts
- api/src/routes/sync.ts
- api/test

## What's been tried


## Log

- 2026-11-27T19:42:18Z [lead] created (backlog)
- 2026-11-28T01:22:57Z [lead] Lead, from task 237's review: the sync hidden-character rule (api/src/routes/sync.ts) refuses LRM, RLM and ALM (U+200E, U+200F, U+061C), which legitimate mixed Hebrew/Arabic text uses; allow them in text fields (not URLs), in step with the phone's SyncText copy. Also: the same calendar link pasted on two phones becomes two rows and its events show twice; consider a stable ID for calendar links (a keyed hash of the link, never the link itself).
- 2026-11-30T22:42:44Z [li] LEAD 2026-11-30: the user decided the refresh window (10:00 to 16:30 UTC) and the 30-minute feed cache both stay. The Alaska/Hawaii and cache questions are closed; the other follow-ups in this task remain.
- 2026-11-30T22:52:28Z [li] status: backlog → todo
- 2026-11-30T22:52:29Z [implementer-6] status: todo → in-progress — claimed by implementer-6
- 2026-11-30T22:55:33Z [implementer-6] Starting items 1-3 (morning-refresh.ts, its tests, architecture text). Task 244 still uncommitted in sync.ts/sync-store.ts, so the sync-side parts of item 5 wait. Plan for item 1: scan sync_sites rows from the cursor in SQL chunks, skip rows sourceOf refuses and keys already taken this run without spending a slot, stop at the 12th distinct key or the end of the list, cursor = offset + rows consumed; the scan is capped so a long junk block still moves the cursor.
