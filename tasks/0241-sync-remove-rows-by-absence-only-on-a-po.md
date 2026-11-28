---
id: 241
title: Sync: remove rows by absence only on a positive signal from the server (epoch or reset reason); says which article has notes too long
status: backlog
owner: 
depends_on: []
created: 2026-11-28T02:59:54Z
updated: 2026-11-28T02:59:54Z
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
