---
id: 254
title: iOS: a line on a phone that received AI search from another phone but has not confirmed here
status: done
owner: implementer-1
depends_on: []
created: 2026-12-01T04:32:02Z
updated: 2026-12-01T04:50:38Z
---

## Goal

The user approved on 2026-11-30 (memory/decisions/2026-11-30-user-decisions.md). Since task 247 the AI mode syncs. A phone that pulled ai_search but has not given its own one-time confirmation (aiSharingConfirmed, never synced) shows the toggle on Use My List and Search now disabled, with no reason. In exactly that state (stored mode is ai_search, interests present, this phone unconfirmed, and every other precondition ready so no other reason line shows) show this line where the AI section's reason lines appear: 'Turn on Let AI Search on this iPhone to use it here.' Nothing else changes: moving the toggle still asks the one-time confirmation. HARD RULE (no AI on a lapsed subscription, ever): this is a text line only; do not edit AIRule.maySend, the send site, the confirmation logic, AISendRuleTests or AISubscriptionRuleTests; a lapsed, free, 2.99, signed-out or unknown phone keeps showing its existing reason line and not this one. Also mark the wording approved in source comments: ListenWords, SyncWords.limitNote and tooLong for listen links and interests, ListenModel.notInUseNote (approved 2026-11-30).

## Acceptance criteria

- [x] Tests: the line shows only in that state and for no other precondition; the hard-rule tests untouched and green; a screenshot on the T218 Test simulator
- [x] xcodebuild test passes on iPhone 17 / iOS 27.2

## Relevant files

- ios/Seasign/AISearch

## What's been tried


## Log

- 2026-12-01T04:32:02Z [li] created (todo)
- 2026-12-01T04:32:02Z [implementer-1] status: todo → in-progress — claimed by implementer-1
- 2026-12-01T04:38:08Z [implementer-1] Added AIConfirmHereNotice (AIRules.swift): pure line(storedMode:interests:confirmed:precondition:) returning the approved text only for ai_search + interests + unconfirmed + .ready (ready already needs the AI tier and a session). AISearchModel.confirmHereLine reads it; nothing that decides a search reads it. AISettingsSection shows it as a third branch after the upsell and precondition.message, styled like them. aiSharingConfirmed is never cleared, so an unconfirmed phone cannot hold a server refusal: four inputs suffice. Debug: -debugAIFromOtherPhone YES (with -debugAI). Approval comments updated (ListenWords header and MARK, SyncWords.limitNote listenLinks, tooLong listenLinks, interestsTooLong, ListenModel.notInUseNote); comments only. Tests: AIConfirmHereLineTests.
- 2026-12-01T04:50:16Z [implementer-1] Verified: xcodebuild test on iPhone 17 (iOS 27.2): Test run with 1490 tests in 153 suites passed, ** TEST SUCCEEDED **, no failed tests; AIConfirmHereLineTests, AISendRuleTests and AISubscriptionRuleTests passed. Screenshot on T218 Test with -debugAI YES -debugAIFromOtherPhone YES -debugSubscription ai -debugAccount signedIn -debugOpenSettings YES -debugSettingsSection ai shows the line under the pill on Use My List, Search now dimmed. Commit d2f58d5.
- 2026-12-01T04:50:16Z [implementer-1] status: in-progress → review
- 2026-12-01T04:50:38Z [implementer-1] LEAD review of d2f58d5: pass. Read the decision function (AIConfirmHereNotice.line: only stored mode ai_search, interests present, unconfirmed, precondition .ready) and the screenshot (the line under the pill on Use My List, Search now dimmed). The diff stat shows no change to AIRule.maySend's tests; the implementer's run: 1490 tests in 153 suites on iPhone 17 / iOS 27.2, including AISendRuleTests and AISubscriptionRuleTests.
- 2026-12-01T04:50:38Z [implementer-1] criterion 1 met: Tests: the line shows only in that state and for no other precondition; the hard-rule tests untouched and green; a screenshot on the T218 Test simulator
- 2026-12-01T04:50:38Z [implementer-1] criterion 2 met: xcodebuild test passes on iPhone 17 / iOS 27.2
- 2026-12-01T04:50:38Z [implementer-1] status: review → done
