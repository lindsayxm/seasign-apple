---
id: 240
title: iOS: small follow-ups from the task 238 and 239 reviews
status: in-progress
owner: implementer-4
depends_on: []
created: 2026-11-27T23:48:40Z
updated: 2026-12-01T00:31:50Z
---

## Goal

Collects low findings left after reviews; none breaks the hard rule. (1) From task 238's re-review: parseRefusal and expireRefusalIfDue in AISearchModel.swift believe a stored refusal day however far ahead it is (a 403 that arrives while the phone's clock runs a year ahead keeps automatic AI off until that date; Search now recovers). Keep the stored day only when it is no more than a day plus a margin ahead of now, as the stored wait already does with its 90,000 s cap; test with inf, 1e300 and a far-future day.

## Acceptance criteria

- [ ] Each item fixed with a test that fails without the fix
- [ ] xcodebuild test passes on iPhone 17 / iOS 27.2 and iPhone 16 / iOS 18.3.1

## Relevant files

- ios/Seasign/AISearch
- ios/SeasignTests

## What's been tried

- First version of the seam-vs-full differential test took insertion points from the random tail's own character boundaries; a tail starting with a mark joins the filler's last letter, so those were not boundaries of the note and the old code split old characters there. The test now takes boundaries from the note itself.

## Log

- 2026-11-27T23:48:40Z [lead] created (backlog)
- 2026-11-28T04:22:25Z [li] LEAD 2026-11-27, from the third review of task 237: in a note over its cap, deleting a joiner or a virama raises the character count and the edit is refused (SavedModel.fittedNotes); rare (undo, a keyboard deleting by scalar). Also: with no starter site left, the starter list lines are not re-keyed, so two phones can each hold an untouched starter line.
- 2026-11-28T05:20:57Z [li] LEAD 2026-11-27, from the fourth review of task 237 (probes in scratchpad t237r4-rv1795841351): (a) SavedModel.fittedNotes locates inserted text by the longest common scalar prefix, so an insertion at the cap can split an old character (dangling virama, lone accent): snap split points to character boundaries of the old text; (b) refusing a 6000-character paste takes about 0.3 s on the main actor; (c) excerpts are clipped to 600 characters but the server cap is 1200 UTF-16 units, so a Devanagari or emoji excerpt holds the row: consider trimming site-derived fields (title, source, excerpt) in the pushed copy; (d) deletions made before a first-ever sign-in that fails on iOS 18.3 can be dropped at the retry (rows come back, no typed text lost).
- 2026-11-30T23:11:00Z [li] LEAD 2026-11-30, from task 232's report: consider calling ASAuthorizationAppleIDProvider.getCredentialState(forUserID:) at launch and treating revoked as signed out (Apple sends the phone no notification when the Apple Account is deleted); the phone already treats a 401 as signed out. Only if the phone keeps the Apple user ID; do not add storage for it without saying so.
- 2026-11-30T23:24:48Z [li] LEAD 2026-11-30, from task 235's report (exact vectors in the task 235 log): (e) SyncText.hiddenIndices in ios/Seasign/Sync/SyncRules.swift: allow the direction marks U+200E, U+200F, U+061C in the pushed copy (the server now accepts them in sync text), still counted as format characters for the joiner check; move the vectors in ios/SeasignTests/SyncTests.swift. (f) Calendar-link dedupe on the phone, no server change: after a pull, among live rows with the same link (trimmed, webcal read as https) keep the earliest createdAt (ties to the smaller ID) and push tombstones for the others, so two phones converge. Mind the task 237 invariants.
- 2026-11-30T23:57:51Z [li] status: backlog → todo
- 2026-11-30T23:57:52Z [implementer-4] status: todo → in-progress — claimed by implementer-4
- 2026-11-30T23:57:52Z [implementer-4] LEAD 2026-11-30, scope for this pass: only the items outside ios/Seasign/Sync (another implementer is in Sync for task 247): the notes editor items (a) and (b) in Saved/, the original items from the task 238 and 239 reviews, the deletion that raises the character count in an over-cap note, and the getCredentialState check if cheap. The Sync items (c) site-derived trimming, (e) direction marks in SyncText, (f) calendar-link dedupe, and the starter-line re-key note move to the phone side of task 241. Test on iPhone 17 / iOS 27.2 only (the user's instruction for this session).
- 2026-12-01T00:16:54Z [implementer-4] implementer-4: testing this pass on iPhone 17 / iOS 27.2 only, per the user's instruction for this session (overrides the second criterion's iOS 18.3.1 run). Another implementer (247) has uncommitted work in ios/Seasign/Sync, Models.swift and AISearchModel.swift (store(mode:), setInterests, reloadFromStore), so tests run in a temporary worktree of HEAD plus only my hunks; only my hunks are staged.
- 2026-12-01T00:16:54Z [implementer-4] getCredentialState: already built, nothing changed. The phone keeps the Apple user ID (AccountModel saves credential.userID through appleUsers at sign-in, AccountModel.swift:392) and AccountModel.checkAppleSignIn (AccountModel.swift:520) asks ASAuthorizationAppleIDProvider.credentialState(forUserID:) (AppleSignIn.swift:128) on every appBecameActive, which ForegroundSteps runs from TodayView at launch and on each return to the foreground; revoked or not found removes the token and signs out.
- 2026-12-01T00:17:01Z [implementer-4] Correction to the note above: TodayView runs ForegroundSteps.run (AccountModel.swift:836), which calls checkAppleSignIn directly before the AI search, at launch (TodayView.swift:132) and on each return to the foreground (TodayView.swift:205).
- 2026-12-01T00:17:48Z [implementer-4] Failing first (HEAD code, new tests, iPhone 17): AISearchWaitTests.anUnbelievableRefusalDayLapsesAtLaunch inf/1e300/far fail (serverRefusal kept, stub.count 0); aRefusalTakenWithTheClockAYearAheadLapsesWhenTheClockIsPutRight fails (stub.count == 2); aLapsedPhoneSendsNothingAfterTheCapDropsAFarDay fails only on serverRefusal == nil (stub.count == 0 holds either way, as it must: the fresh read decides). NotesEditorTests: anInsertionBeforeAnOldConjunct / ...OldAccent (old character split), aDeletionThatRaisesTheCharacterCountIsTaken (3 refusals), refusingALongPasteIsQuick (0.36-0.45 s), aLongPasteThatJoinsTheTextAfterItIsRefusedQuickly (0.35 s), everyResultKeepsTheOldTextWhole (4 random edits that split an old character) all fail.
- 2026-12-01T00:17:49Z [implementer-4] tried: First version of the seam-vs-full differential test took insertion points from the random tail's own character boundaries; a tail starting with a mark joins the filler's last letter, so those were not boundaries of the note and the old code split old characters there. The test now takes boundaries from the note itself.
- 2026-12-01T00:31:50Z [implementer-4] Fixes. (1) Refusal day: AISearchModel.expireRefusalIfDue keeps a stored day only while keepsRefusal(until:now:) holds, ahead and at most longestStoredWait (90,000 s) ahead (AISearchModel.swift:470-479); parseRefusal drops a non-finite day (AISearchModel.swift:677-680), so refusalRaw's Int() never sees one. NOTE: these AISearchModel hunks were committed inside 7c52e80 [#247], which committed AISearchModel.swift whole while my hunks were in the working tree; my commit 6d6cd2f holds the tests. AIRule.maySend, the send site, AISendRuleTests and AISubscriptionRuleTests untouched. (2) SavedModel.fittedNotes (SavedModel.swift:210-288): common start and end computed each on its own; one run of scalars deleted is always taken; for an insertion the split is the latest boundary between the old text's characters within the range where the scalars agree, refused when there is none; the seams are judged with staysApart on the two characters beside each (before-seam once, after-seam walked down), then one whole comparison confirms (falls back to the old whole-comparison walk if it ever disagrees). (3) notesCounter(_:region:) takes the phone's region (default .autoupdatingCurrent) and still formats 2,000 in en_US; the test passes de_DE, fr_FR, hi_IN, ar_SA, ar_EG, de_CH, sv_SE, pt_BR; with the format changed to .locale(region) it fails for 7 of them (checked, then reverted). Limitation: a change to format with the process's current locale would not fail on an en_US simulator.
- 2026-12-01T00:31:50Z [implementer-4] Timing (debug build, iPhone 17 sim): refusing the 6,000-character paste took 0.36-0.45 s before, 0.003 s now; the lone-accent paste 0.35 s before, 0.003-0.006 s now; bounds set at 60 ms. Differential test seamChecksAgreeWithTheFullComparison keeps the task 237 code as an oracle and compares 400 seeded insertions at the note's character boundaries (the oracle makes it take about 9 s); everyResultKeepsTheOldTextWhole checks 1,500 seeded edits of every kind.
