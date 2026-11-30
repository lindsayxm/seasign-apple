---
id: 245
title: iOS: three wording changes the user approved on 2026-11-30
status: in-progress
owner: implementer-4
depends_on: []
created: 2026-11-30T22:48:36Z
updated: 2026-11-30T22:48:36Z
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
