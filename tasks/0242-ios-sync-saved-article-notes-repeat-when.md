---
id: 242
title: iOS sync: saved-article notes repeat when merged (one copy per remote edit while a row has never synced; a trim comes back after a lost push answer)
status: in-progress
owner: implementer-5
depends_on: []
created: 2026-11-28T06:08:55Z
updated: 2026-11-30T22:52:28Z
---

## Goal

From the fifth review of task 237 (probes in scratchpad t237r5-rv1795844866/ios/SeasignTests/ReviewProbes237R5.swift: probeR5HeldByExcerptGrowthPerOlderRemoteEdit, probeR5PushFailingGrowthPerNewerRemoteEdit, probeR5LostAnswerThenTrimIsKept). Nothing typed is lost, but while a saved article has never synced each distinct remote edit appends the other phone's whole note, and this phone's own echo is merged back after a lost answer so deleted text returns. Causes at SyncEngine.swift 996-1001 and 1035 (f75ab83). Do not revert those hunks: they close real losses. Likely needs the phone to remember what it last merged or sent (a hash) so superseded text and its own echo are recognised. Also: test the delete of an owner the engine's context does not show; the test anExcerptOverItsCapOnASyncedRowLosesToANewerServerCopy asserts a state the app cannot reach.

## Acceptance criteria

- [ ] The three probes pass and no earlier sync test or probe that guards against lost notes fails
- [ ] xcodebuild test passes on both runtimes

## Relevant files


## What's been tried


## Log

- 2026-11-28T06:08:55Z [li] created (backlog)
- 2026-11-30T22:52:28Z [li] status: backlog → todo
- 2026-11-30T22:52:28Z [implementer-5] status: todo → in-progress — claimed by implementer-5
