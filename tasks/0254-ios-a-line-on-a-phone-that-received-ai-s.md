---
id: 254
title: iOS: a line on a phone that received AI search from another phone but has not confirmed here
status: in-progress
owner: implementer-1
depends_on: []
created: 2026-12-01T04:32:02Z
updated: 2026-12-01T04:32:02Z
---

## Goal

The user approved on 2026-11-30 (memory/decisions/2026-11-30-user-decisions.md). Since task 247 the AI mode syncs. A phone that pulled ai_search but has not given its own one-time confirmation (aiSharingConfirmed, never synced) shows the toggle on Use My List and Search now disabled, with no reason. In exactly that state (stored mode is ai_search, interests present, this phone unconfirmed, and every other precondition ready so no other reason line shows) show this line where the AI section's reason lines appear: 'Turn on Let AI Search on this iPhone to use it here.' Nothing else changes: moving the toggle still asks the one-time confirmation. HARD RULE (no AI on a lapsed subscription, ever): this is a text line only; do not edit AIRule.maySend, the send site, the confirmation logic, AISendRuleTests or AISubscriptionRuleTests; a lapsed, free, 2.99, signed-out or unknown phone keeps showing its existing reason line and not this one. Also mark the wording approved in source comments: ListenWords, SyncWords.limitNote and tooLong for listen links and interests, ListenModel.notInUseNote (approved 2026-11-30).

## Acceptance criteria

- [ ] Tests: the line shows only in that state and for no other precondition; the hard-rule tests untouched and green; a screenshot on the T218 Test simulator
- [ ] xcodebuild test passes on iPhone 17 / iOS 27.2

## Relevant files

- ios/Seasign/AISearch

## What's been tried


## Log

- 2026-12-01T04:32:02Z [li] created (todo)
- 2026-12-01T04:32:02Z [implementer-1] status: todo → in-progress — claimed by implementer-1
