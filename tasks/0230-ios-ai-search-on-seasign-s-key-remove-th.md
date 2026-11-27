---
id: 230
title: iOS: AI search on Seasign's key: remove the key screen, provider choice, Keychain key and cap slider; the Anthropic notice; the new discover call
status: done
owner: implementer-2
depends_on: []
created: 2026-11-27T16:40:41Z
updated: 2026-11-27T20:59:47Z
---

## Goal

Read plans/2026-11-27-two-tiers-and-own-ai-key.md, memory/decisions/2026-11-27-user-decisions.md and memory/decisions/2026-11-24-subscription-gate-and-ai-lapse-rule.md (the HARD RULE) first. After the API's discover change and sign-in exist. Remove the key screen, the provider choice, the stored Keychain LLM key (delete it from the Keychain once on upgrade of the app) and the daily-cap slider with the phone's own cap, and their tests (the user approved the deletions). The discover call sends the session token, no key and no provider; handle the new answers: 403 subscription_required, the daily limit with a kept result, 503. The AI section says 'AI search sends your interests to Anthropic's Claude.' and the first time AI search is turned on the person confirms once (stored; declining leaves it off). The hard rule: no request unless Subscribed, tier ai and signed in.

## Acceptance criteria

- [x] Tests: no discover request for base, lapsed, free, unknown or signed-out; the confirmation gates the first turn-on; the daily-limit and kept-result answers are shown; no code path reads or writes an LLM key
- [x] Screenshots of the AI section and the confirmation; xcodebuild test passes on both runtimes

## Relevant files

- ios/Seasign/AISearch
- ios/Seasign/Settings
- ios/SeasignTests

## What's been tried

- A ScrollViewReader in a Settings section's background does not scroll: ScrollViewProxy.scrollTo only reaches scroll views the reader contains. The reader now wraps SheetScaffold's ScrollView (DEBUG -debugSettingsSection).
- confirmationDialog for the one-time Anthropic confirmation: on iOS 27.2 it renders as a popover with no visible 'Not now' (tap outside only). Replaced with .alert, which shows both buttons.
- Pinning the AI section's lock in SettingsViewWiringTests with the interests field: a multi-line (axis: .vertical) TextField reports no .notEnabled trait to VoiceOver even when disabled. The 'AI search' pill is pinned instead.
- AISendRuleTests.swift was added after xcodegen generate and so was not compiled into the test target for the first full runs (1066/1067 tests). Found while trying a mutation run; regenerated the project, the suite now runs (8 tests) and the mutations fail it.

## Log

- 2026-11-27T16:40:41Z [lead] created (backlog)
- 2026-11-27T17:37:53Z [lead] Lead: first step here is npm run openapi in api/ (task 224 deliberately left the spec unwritten so the iOS lane kept building), then the Swift client regenerates at build.
- 2026-11-27T18:16:26Z [lead] depends on: #14, #224 → #224
- 2026-11-27T18:16:27Z [lead] Lead: order changed. This task now comes BEFORE task 14 (sign-in): it regenerates the spec (which by then also holds the sync routes of task 222 and the link route) and makes the app compile again. Sign-in does not exist yet, so build the discover call on a session-token source that task 14 will fill: with no token, no request is sent (the hard rule's 'signed out' case), tested.
- 2026-11-27T18:47:09Z [lead] status: backlog → todo
- 2026-11-27T18:47:49Z [lead] depends on: #224 → none
- 2026-11-27T18:47:49Z [implementer-2] status: todo → in-progress — claimed by implementer-2
- 2026-11-27T18:47:49Z [lead] Lead: claimed while task 224 is in its second review (its code is committed: eb9125d, 64ebc7e, 5abc3dc, 7c99dd6; the rework changed no route schema). Generate the spec from COMMITTED code only: another implementer has uncommitted work for DELETE /v1/account in api/. Make a clean export of HEAD's api/ in the scratchpad (git archive), link node_modules, run npm run openapi there and copy the resulting openapi.json into openapi/; check that the diff holds only discover, the link route's 503 text and the ten sync operations. Sync routes are in the spec but the phone does not call them until task 14.
- 2026-11-27T19:13:40Z [implementer-2] Spec regenerated from a git archive of HEAD's api/ and openapi/ in the scratchpad (node_modules symlinked), npm run openapi there, openapi.json copied in. Diff checked with a script: discover (no x-llm-key, no provider, kept added, bearerAuth, 401/403/429 daily_limit_reached/503 added, 402 gone, Retry-After now required), the link route's 503 text, ten sync operations and 26 Sync* schemas; nothing else changed.
- 2026-11-27T19:13:40Z [implementer-2] Built: Account/SessionToken.swift (SessionToken redacted, SessionTokenStore, KeychainSessionTokenStore service seasign.session-token, SessionBearer middleware adding Authorization: Bearer only to the spec's bearerAuth operations and throwing SessionMissing without a token or over http in Release), Store/Keychain.swift (KeychainFailure moved here, LegacyLLMKey.removeOnce: deletes service seasign.llm-api-key account default once, flag in UserDefaults set only on success/not found). AIRule.maySend(subscription:signedIn:confirmed:), SearchGate and AISearchModel rewritten; Settings.aiSharingConfirmed added (old AI fields and SearchCount kept in the schema, unread). Removed APIKeyStore.swift, the key/provider/cap UI, RawKeyHeader, DailyCap, KeyStatus, the cap/spacing/count logic.
- 2026-11-27T20:08:18Z [implementer-2] tried: A ScrollViewReader in a Settings section's background does not scroll: ScrollViewProxy.scrollTo only reaches scroll views the reader contains. The reader now wraps SheetScaffold's ScrollView (DEBUG -debugSettingsSection).
- 2026-11-27T20:08:18Z [implementer-2] tried: confirmationDialog for the one-time Anthropic confirmation: on iOS 27.2 it renders as a popover with no visible 'Not now' (tap outside only). Replaced with .alert, which shows both buttons.
- 2026-11-27T20:08:18Z [implementer-2] tried: Pinning the AI section's lock in SettingsViewWiringTests with the interests field: a multi-line (axis: .vertical) TextField reports no .notEnabled trait to VoiceOver even when disabled. The 'AI search' pill is pinned instead.
- 2026-11-27T20:08:18Z [implementer-2] tried: AISendRuleTests.swift was added after xcodegen generate and so was not compiled into the test target for the first full runs (1066/1067 tests). Found while trying a mutation run; regenerated the project, the suite now runs (8 tests) and the mutations fail it.
- 2026-11-27T20:13:09Z [implementer-2] Spec: re-exported HEAD twice as other tasks committed; final openapi.json matches HEAD 40d0e47's api/ (commit 7b585a2): the earlier diff plus DELETE /v1/account (task 223, bearerAuth, its 503 text from task 234) and task 233's sync schema changes; SessionBearer.operations has the 13 bearerAuth operations (a test reads them from openapi.json). Confirmation is an alert (Turn on AI search / Not now). Mutations, each run against AISendRuleTests and each failing it: maySend without signedIn (theRuleNeedsAllFour), run() without the Keychain re-read (aSignOutSinceLaunchIsCaughtBeforeTheSend), confirmed removed from gate, maySend and run's guard (notConfirmedSendsNothing, theGateNeedsAllFour, theRuleNeedsAllFour). Full suites after xcodegen generate: iPhone 17 / iOS 27.2 'Test run with 1075 tests in 113 suites passed after 121.411 seconds.' ** TEST SUCCEEDED **; iPhone 16 / iOS 18.3.1 'Test run with 1075 tests in 113 suites passed after 100.593 seconds.' ** TEST SUCCEEDED **. Screenshots (iPhone 17, launch arguments only, sample data, -debugGoogle sample so no real names): t230-ai-section-ai-tier.png, t230-ai-confirmation.png, t230-ai-section-base-tier.png in the session scratchpad.
- 2026-11-27T20:13:14Z [implementer-2] status: in-progress → review
- 2026-11-27T20:58:43Z [implementer-2] criterion 1 met: Tests: no discover request for base, lapsed, free, unknown or signed-out; the confirmation gates the first turn-on; the daily-limit and kept-result answers are shown; no code path reads or writes an LLM key
- 2026-11-27T20:58:43Z [implementer-2] criterion 2 met: Screenshots of the AI section and the confirmation; xcodebuild test passes on both runtimes
- 2026-11-27T20:58:43Z [implementer-2] review: pass, with one follow-up to fix before task 14 stores a token. Verified myself on a git archive of 7b585a2: full suite iPhone 17/iOS 27.2 'Test run with 1075 tests in 113 suites passed' ** TEST SUCCEEDED **, iPhone 16/iOS 18.3.1 the same (1075, AISendRuleTests included, 0 failures). Mutations (each alone, AI suites): maySend without signedIn, run without readSession, confirmed out of the gate / maySend / all three, SessionBearer token guard passing through, run without the subscription re-read: all fail the suite. Survived: SeasignAPI.swift:583 guard removed (middleware still stops it; layer not pinned alone); run using subscription.access after refresh() (differs only for a cancelled read; not pinned). Release simulator build: strings finds none of test-session-not-real, debugAI, debugAIConfirmation, debugSettingsSection, InMemorySessionTokenStore, x-llm-key (positive control: Debug dylib has them). Spec: npm run openapi on a clean export of 40d0e47 (old file removed first) equals openapi.json byte for byte; HEAD also current. Screenshots: the approved line is exact. Follow-up (medium, cost not money): nextSearchAt and serverRefusal are in memory only and no hold follows 400/500/502/503/network: measured with a stub, after a 200 each relaunch sends one more request (1 then 3 after two relaunches), after a 403 a relaunch sends again, and after 400/500/502/503 every automatic trigger sends (5 triggers, 5 requests). Each request costs the server a session read, the AI gate (an Apple re-check when over an hour) and an upsert attempt; the 'at no cost' comments (AISearchModel.swift:32-33, AIRules.swift:444-446, architecture task 230 entry) are wrong. Persist the next-search time and add a short hold after try-later failures. Lows: confirming with no interests stores the confirmation but 'Turn on AI search' does not turn it on; a 401 whose Keychain delete fails (try?, AISearchModel.swift:339) repeats on each trigger; no test reads back the session token item's accessibility/synchronizable attributes; DEBUG debugFallback (SeasignApp.swift:178) gets the user store's context. Open: TodayView .task (TodayView.swift:104-113) has no active-scene check and the app has remote-notification background mode; whether a background push launch reaches it is unverified. New wording not approved: alert title, message, both buttons; 'AI search runs once a day.'; sign-in, daily-limit, kept, timeout, provider and 503 messages; the Search now hint.
- 2026-11-27T20:59:47Z [lead] status: review → done
