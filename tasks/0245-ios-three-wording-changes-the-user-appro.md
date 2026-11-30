---
id: 245
title: iOS: three wording changes the user approved on 2026-11-30
status: in-progress
owner: implementer-4
depends_on: []
created: 2026-11-30T22:48:36Z
updated: 2026-11-30T23:09:40Z
---

## Goal

The user approved all wording on 2026-11-30 (memory/decisions/2026-11-30-user-decisions.md) with these changes. (1) ios/Seasign/Subscription/SettingsGate.swift, the fallback line 'AI search is part of the plan with AI search.' becomes 'AI search needs the plan with AI search.' (2) ios/Seasign/AISearch/AIRules.swift, AISharingNotice alert message becomes 'AI search sends your interests to Anthropic's Claude, which searches the web for new articles on them. Your interests are kept in your Seasign account. Seasign asks you once.' (3) ios/Seasign/Saved/SavedModel.swift, the full-notes line shows the limit with a grouping comma: 'Notes are full (2,000 characters)'. Update the tests that pin these strings and the source comments that call the wording unapproved (it is approved now for UpgradeWords, the AI section, AccountWords, SyncWords, notInUseNote and the notes counter). Do not change the failed-search messages: another task does.

## Acceptance criteria

- [ ] The three strings read as given; tests updated
- [ ] xcodebuild test passes on both runtimes; a screenshot of the confirmation alert on a test simulator

## Relevant files

- ios/Seasign/Subscription/SettingsGate.swift
- ios/Seasign/AISearch/AIRules.swift
- ios/Seasign/Saved/SavedModel.swift

## What's been tried


## Log

- 2026-11-30T22:48:36Z [li] created (todo)
- 2026-11-30T22:48:36Z [implementer-4] status: todo → in-progress — claimed by implementer-4
- 2026-11-30T22:53:53Z [implementer-4] Three strings changed: UpgradeWords.aiPlanLineWithoutPrice (SettingsGate.swift), AISharingNotice.message (AIRules.swift), notes counter (SavedModel.swift). The notes limit is formatted from notesLimit with a fixed en_US locale (.number.grouping(.automatic).locale(en_US)) so it reads 2,000 in every region; the sync note's 1,000 is a plain literal, so there was no helper to reuse, and a literal 2,000 would drift from the constant. Comments that called the wording a draft or unapproved now say approved 2026-11-30: UpgradeWords header, AccountWords header and signedOutDeletionUnconfirmed, SyncWords, both notInUseNote, notes counter. Failed-search messages (AISearchProblem) untouched. Tests: AISubscriptionRuleTests and SyncRound3Tests pins updated; new AIRulesTests.theConfirmationMessageIsTheUsersWording pins the full message.
- 2026-11-30T23:09:40Z [implementer-4] Task 242 (implementer-5) is editing ios/Seasign/Sync/SyncEngine.swift and SyncLocal.swift at the same time; its in-progress SyncLocal change did not compile, so the iOS 18.3 run in the main tree failed to build (not this task's code). Verification moved to a detached worktree in the scratchpad at HEAD plus only this task's hunks; the commit stages only this task's SyncEngine hunk (the SyncWords comment).
