---
id: 252
title: iOS: sync Listen links; small Listen and audio follow-ups
status: in-progress
owner: implementer-4
depends_on: []
created: 2026-12-01T03:09:14Z
updated: 2026-12-01T03:11:01Z
---

## Goal

Plan plans/2026-11-30-listen.md item 7, after task 241 round 2 (same files). (1) Sync ListenLink through /v1/sync/listen-links like the other collections (SyncTable entry, marks, tombstones on removal, limit 20 with the limit note, the task 241 contract, starter rows with fixed IDs and the starter time so two phones do not duplicate them); a podcast link is stored in the canonical form resolve returns. SessionBearer.operations lists the two operations (task 241 round 2 may have done it). Follow the task 237 data-safety rules; tests with the fake server. (2) From the task 250 live check: in Settings with rows in the Listen list the keyboard covers Add link and Return may not submit: make the field submit on Return and keep the button reachable. (3) ios/Seasign/Voice/SystemSpeech.swift makes audio session calls on the main thread (lines 82-83, 154, 248-249, 253) and will log the same Hang Risk issue the Listen player did: move them off the main thread the same way, without changing behaviour. (4) A podcast's queued session activation must not land after the microphone's setCategory(.record). (5) TodayActivity.refreshLoopRuns checks only that Today is showing, not that the app is active: with the audio background mode Today's minute loop would keep asking for the sky in the background while a podcast plays; make it stop when the app is not active. Test on iPhone 17 / iOS 27.2.

## Acceptance criteria

- [ ] Tests for the sync of listen links (both ways, removal, limit, starters not duplicated) and for items 2 to 5 where a rule can be tested
- [ ] xcodebuild test passes on iPhone 17 / iOS 27.2

## Relevant files

- ios/Seasign/Sync
- ios/Seasign/Listen
- ios/Seasign/Voice

## What's been tried


## Log

- 2026-12-01T03:09:14Z [li] created (backlog)
- 2026-12-01T03:11:01Z [li] LEAD 2026-11-30: (6) from task 241 round 2: an intermittent crash in the test suite (SwiftData fatal error 'model instance was destroyed by calling ModelContext.reset'; stack Site.id <- FeedModel.apply <- FeedModel.refresh <- the Task started in SeasignApp.wireSync's onApplied): a feed refresh started by one test's wiring outlives that test's container. Make that refresh safe when its container is gone or stop it in tests; check whether the same can happen in the app (a refresh outliving a store reset at sign-out or account deletion) and say so. SessionBearer.operations already lists the two listen operations (done in task 241 round 2). Test on iPhone 17 / iOS 27.2 only.
- 2026-12-01T03:11:01Z [li] status: backlog → todo
- 2026-12-01T03:11:01Z [implementer-4] status: todo → in-progress — claimed by implementer-4
