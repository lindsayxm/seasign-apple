---
id: 242
title: iOS sync: saved-article notes repeat when merged (one copy per remote edit while a row has never synced; a trim comes back after a lost push answer)
status: review
owner: implementer-5
depends_on: []
created: 2026-11-28T06:08:55Z
updated: 2026-11-30T23:57:15Z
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
- 2026-11-30T23:13:15Z [implementer-5] Tests first: the reviewer's three probes ported to new ios/SeasignTests/SyncNotesRepeatTests.swift (aHeldRowTakesEachOlderRemoteEditInPlaceOfTheLast = probeR5HeldByExcerptGrowthPerOlderRemoteEdit, aRowWhosePushesFailTakesEachNewerRemoteEditInPlaceOfTheLast = probeR5PushFailingGrowthPerNewerRemoteEdit, aTrimAfterALostAnswerStaysATrim = probeR5LostAnswerThenTrimIsKept; each also pins the exact expected note). Run against HEAD 9dba0f3 (clean archive export, iPhone 16 / iOS 18.3.1): all 3 fail, 6 issues: :66 count('Theirs v') <= 2 and :68 notes == 'Mine\n\nTheirs v4'; :98 count <= 2 and :99 final == 'Theirs v4\n\nMine'; :128 notes == 'Mine only' and :129 server == 'Mine only' (line numbers of that 3-test file).
- 2026-11-30T23:34:54Z [implementer-5] Fix (SyncMark.notesJoined/notesSent, SyncNotes.merge in SyncLocal.swift, used by both merge branches of SyncEngine.apply; push records notesSent before the request; SyncMark.known(at:) clears both whenever the server is known to hold the row). New suite SyncNotesRepeatTests 10/10 on iPhone 16 / iOS 18.3.1. Reviewer probes R2Port, R3, R4, R5 (68) run in a scratch copy of the working tree on iOS 18.3.1: the R5 file passes whole (its :61, :96, :159 failed at f75ab83); the only failures are the known ones from the fifth review: 3 restore probes (task 241), probeEditingALongNoteKeepsItsTail, probeFittedNotesJoinerDeletionInOverCapNote :504/:508, probeR4ShiftedInsertion* :474/:475/:487, probeR4FittedNotesWorstCaseTime :500 (task 240), probeWipeSaveFailureSendsAsDeletionsToB :129/:132/:133, probeR4FirstEverSignInFailedContextOwner :216 (iOS 18.3 accepted item).
- 2026-11-30T23:44:00Z [implementer-5] Committed 8d7f2c2 (SyncEngine.swift, SyncLocal.swift, SyncModels.swift, new SyncNotesRepeatTests.swift, memory/architecture.md addendum). Full suites on the working tree: iPhone 16 / iOS 18.3.1 'Test run with 1324 tests in 140 suites passed after 124.774 seconds' ** TEST SUCCEEDED **; iPhone 17 / iOS 27.2 'Test run with 1324 tests in 140 suites passed after 189.013 seconds' ** TEST SUCCEEDED **; 0 '✘ Test' lines on either. No assertion in an earlier test changed. Not done (outside the criteria, left open): the Goal's 'Also' items, a test of the on-disk delete of an owner the engine's context does not show, and anExcerptOverItsCapOnASyncedRowLosesToANewerServerCopy asserting an unreachable state.
- 2026-11-30T23:57:15Z [implementer-5] Added aTrimWhosePushFailsAfterTheEchoMeetsANewerRemoteEdit (lost answer, trim, echo pulled and not merged, the trim's push 503, newer remote edit: 'Theirs, edited\n\nMine only' on phone and server), committed b857c41. Final suites with it (working tree, other implementers' uncommitted changes included): iPhone 17 / iOS 27.2 'Test run with 1331 tests in 140 suites passed after 185.852 seconds' ** TEST SUCCEEDED **, 0 '✘ Test'; iPhone 16 / iOS 18.3.1 (already running when the lead switched to iPhone 17 only) 'Test run with 1331 tests in 140 suites passed after 129.193 seconds' ** TEST SUCCEEDED **, 0 '✘ Test'. For review: once the old block is stripped, the round 3 'one text holds the other' rule applies to this phone's own part at every remote version (mine 'Call', v1 'Buy milk', v2 'Call mum' ends as 'Call mum'). Same rule as before, applied more often. Derived data deleted.
- 2026-11-30T23:57:15Z [implementer-5] status: in-progress → review
