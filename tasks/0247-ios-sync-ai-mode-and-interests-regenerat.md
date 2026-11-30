---
id: 247
title: iOS: sync AI mode and interests; regenerate the spec and client for the API changes of 2026-11-30
status: in-progress
owner: implementer-3
depends_on: []
created: 2026-11-30T23:12:23Z
updated: 2026-11-30T23:57:51Z
---

## Goal

Phone side of task 244 (read its log and its entry in memory/architecture.md for the exact keys, formats and caps). Add aiMode and aiInterests to SyncSettingKey, SyncLocal.settings() and take(); change times stamped by AISearchModel.store(mode:) and setInterests (nil = SyncTime.starter); send my_list and an empty string for nil; clean the pushed copy with SyncText.clean and hold it as too long over 8000 UTF-16 units, never cut (and tell the person, like the other too-long notes; new wording goes to the user for approval). Regenerate openapi/openapi.json with npm run openapi from a clean export of HEAD and update SyncAPI. HARD RULE (no AI on a lapsed subscription, ever): a pulled ai_search only sets the stored choice; it never starts a search, never skips the per-phone one-time confirmation (aiSharingConfirmed is deliberately not synced) and never loosens AIRule.maySend or the subscription checks; ai_search with no interests reads as my_list. Tests for each of these, including a lapsed and a 2.99 phone that pulls ai_search. Follow the data-safety invariants of task 237 (decisions from current state, text never altered on the phone); an additive store change needs a migration test. Fix the comments that still say these keys are not synced.

## Acceptance criteria

- [ ] Tests with the fake server: both keys sync both ways, per-key last writer wins, the too-long hold, the hard-rule cases; the spec and client regenerated and the app builds
- [ ] xcodebuild test passes on both runtimes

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
