---
id: 247
title: iOS: sync AI mode and interests; regenerate the spec and client for the API changes of 2026-11-30
status: done
owner: implementer-3
depends_on: []
created: 2026-11-30T23:12:23Z
updated: 2026-12-01T00:45:35Z
---

## Goal

Phone side of task 244 (read its log and its entry in memory/architecture.md for the exact keys, formats and caps). Add aiMode and aiInterests to SyncSettingKey, SyncLocal.settings() and take(); change times stamped by AISearchModel.store(mode:) and setInterests (nil = SyncTime.starter); send my_list and an empty string for nil; clean the pushed copy with SyncText.clean and hold it as too long over 8000 UTF-16 units, never cut (and tell the person, like the other too-long notes; new wording goes to the user for approval). Regenerate openapi/openapi.json with npm run openapi from a clean export of HEAD and update SyncAPI. HARD RULE (no AI on a lapsed subscription, ever): a pulled ai_search only sets the stored choice; it never starts a search, never skips the per-phone one-time confirmation (aiSharingConfirmed is deliberately not synced) and never loosens AIRule.maySend or the subscription checks; ai_search with no interests reads as my_list. Tests for each of these, including a lapsed and a 2.99 phone that pulls ai_search. Follow the data-safety invariants of task 237 (decisions from current state, text never altered on the phone); an additive store change needs a migration test. Fix the comments that still say these keys are not synced.

## Acceptance criteria

- [x] Tests with the fake server: both keys sync both ways, per-key last writer wins, the too-long hold, the hard-rule cases; the spec and client regenerated and the app builds
- [x] xcodebuild test passes on both runtimes

## Relevant files

- ios/Seasign/Sync
- ios/Seasign/AISearch/AISearchModel.swift
- openapi/openapi.json

## What's been tried


## Log

- 2026-11-30T23:12:23Z [li] created (backlog)
- 2026-11-30T23:57:51Z [li] depends on: #242, #246, #235, #241 → none
- 2026-11-30T23:57:51Z [li] status: backlog → todo
- 2026-11-30T23:57:51Z [implementer-3] status: todo → in-progress — claimed by implementer-3
- 2026-12-01T00:27:28Z [implementer-3] Spec regenerated with npm run openapi at HEAD (api/ and openapi/ clean, so no export needed): carries tasks 235, 241, 243, 244. SyncAPI: SyncPage gains resetReason/epoch, pullSettings returns SyncSettingsPull (settings, epoch, unreadable); carried only, removal-by-absence, size guard and cursors untouched (phone side of 241). SyncSettingKey gains aiInterests and aiMode (in that order; a pull applies keys in allCases order). Settings.aiModeChangedAt/aiInterestsChangedAt (additive) stamped only by AISearchModel.store(mode:) and setInterests. Interests pushed as a SyncText.clean copy, held tooLong over 8000 UTF-16 units (SyncEngine.interestsTooLong, note under the interests: SyncWords.interestsTooLong, wording for approval). A pulled ai_search with no parsed interest is kept as Use My List with the server's time (never pushed back), taken again when interests arrive. SyncChanges.ai -> AISearchModel.reloadFromStore (memory only, nothing sent, confirmed untouched). unreadable keys skipped (value and mark kept). A settings push carrying interests answered 503 or 400 goes again without them (503: cycle continues, backs off at end; 400: interests held refused only when the rest went or they went alone). Second one-time migration sync-247-ai-once stamps a pre-existing ai_search mode and non-empty interests. AISettingsSection's draft follows pulled interests when it held the stored text.
- 2026-12-01T00:27:28Z [implementer-3] Why the 503/400 fallback is here and not in 241: before this task the phone never pushed aiInterests, so a server without SYNC_ENCRYPTION_KEY never failed a settings push; with it, every phone's first push would 503 and the whole cycle (collections too) would stop. Why the one-time stamp: sync-237-once already ran on existing stores, so without it a chosen mode/interests carried the starter time and a fresh phone's empty defaults pushed first would win (equal time = stale) and overwrite the person's interests.
- 2026-12-01T00:30:19Z [implementer-3] Verified: full suite on iPhone 17 (iOS 27.2) in a worktree of HEAD 4ddeeea plus this change (the other implementer's unfinished SavedModel/AISearchWaitTests left out): Test run with 1350 tests in 141 suites passed, ** TEST SUCCEEDED **. iOS 18 not run (the lead's instruction for this session). No screenshot: the simulator is unit tests only; the new note and the draft fix in AISettingsSection are untested SwiftUI. Commits 7c52e80, then the 400-hold fix.
- 2026-12-01T00:30:19Z [implementer-3] status: in-progress → review
- 2026-12-01T00:44:57Z [implementer-3] criterion 1 met: Tests with the fake server: both keys sync both ways, per-key last writer wins, the too-long hold, the hard-rule cases; the spec and client regenerated and the app builds
- 2026-12-01T00:44:57Z [implementer-3] criterion 2 met: xcodebuild test passes on both runtimes
- 2026-12-01T00:44:57Z [implementer-3] review: PASS on 2e16f06, with one ruling for the lead and two follow-ups. Criterion 2 ticked on the iPhone 17 (iOS 27.2) only, as the lead asked; iOS 18.3 was not run. Full suite in a clean export: 1350 tests in 141 suites passed, TEST SUCCEEDED. Spec: npm run openapi in the export gives output byte-identical to openapi/openapi.json. HARD RULE holds: AIRules.swift, AISendRuleTests and AISubscriptionRuleTests are unedited. The only send site is still behind a fresh subscription.refresh(), AIRule.maySend(signedIn, confirmed) and SearchGate. reloadFromStore never touches confirmed. aiSharingConfirmed is not in SyncSettingKey. Probes (T247ReviewProbes, in the export only) sent no search after a pull of ai_search plus interests for free, unknown, lapsed and 2.99; signed out; signed out after the pull; AI tier then a fresh read of lapsed, 2.99, unknown or free; and an unconfirmed phone over many pulls. Data: fresh-install defaults never win. A fresh phone while the interests are unreadable keeps the account's text. A 400 twice then the interests alone makes 3 pushes in all, then they are held. Observed saves stay bounded. resetReason and epoch are only carried. The migration test's old Settings matches 4ddeeea plus the two new fields. FOR THE LEAD'S RULING (data): sync-247-ai-once stamps interests from before 247 with the migration time. A phone that edits its interests on this build at T1 therefore loses them, on the account and on itself, to an older phone whose store from before 247 opens later (probe rvUpgradeOrderStaleStoreAfterANewerEdit: comets replaced by the old text). This follows the task 237 rule, and only stores from before 247 are affected (nothing is shipped). Stamping SyncTime.starter+1 ms instead would still beat fresh defaults without beating real edits. FOLLOW-UP: while the server has no SYNC_ENCRYPTION_KEY, every phone, even one whose person never typed interests ("" at the starter time never acknowledged), ends each cycle in backOff(). retryAt then blocks every kick, so a new list item waits 25, 60 ... 1800 s (probe rvKeyMissingThrottlesAllSyncForAFreshPhone). This is not a loop. FOLLOW-UP: 7c52e80 also carries task 240's refusal-day code in AISearchModel (its tests came in 6d6cd2f). The Settings draft onChange is SwiftUI and was checked by reading only.
- 2026-12-01T00:45:35Z [implementer-3] status: review → done
