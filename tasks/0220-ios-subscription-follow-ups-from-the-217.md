---
id: 220
title: iOS subscription: follow-ups from the #217 reviews
status: in-progress
owner: implementer-2
depends_on: []
created: 2026-11-25T01:03:30Z
updated: 2026-11-27T18:14:37Z
---

## Goal

Left from task 217's two reviews; none breaks the hard rule. (1) A lapsed person cannot remove their AI key (the whole AI section is disabled in read-only Settings): waits for the user's decision on the AI key section. (2) Free and Unknown popups have no VIEW SETTINGS, so someone offline cannot disconnect Google or remove a calendar link: the user's decision. (3) The 'Checking your subscription…' popup has no Try again if the first read never lands; Settings that turns read-only on an Unknown re-read has none either. (4) Disabled category chips, field rules and the 'New events go to' chevron do not look disabled. (5) Tests that pass with the view wiring removed: the .settingsAction tags, the colour block's isEnabled pass-through and VoiceOver guards; no test for a cancelled newest read with an older one in flight; the finish check runs on iOS 26+ only. (6) The zip prompt on Today could open the zip sheet directly for a person who is not Subscribed. (7) -debug* flags other than -debugAI and -debugOpenSettings that reach Settings by a tap need -debugSubscription subscribed.

## Acceptance criteria

- [ ] Each item fixed, or closed with the user's decision recorded
- [ ] Suite passes on both runtimes

## Relevant files

- ios/Seasign/Subscription
- ios/Seasign/Settings
- ios/SeasignTests

## What's been tried

- CancellableSubscriptionStore for a per-read cancel test: its onCancel resumes every waiting read, so cancelling one tap also ended the other (test failed); replaced by GatedSubscriptionStore with per-read answer/cancel.

## Log

- 2026-11-25T01:03:30Z [li] created (backlog)
- 2026-11-25T02:29:59Z [li] From task 218's review: no test that SeasignApp.start calls StarterContent.open() or that TodayView passes showsCalendarPrompt (screenshots only); a crash or failed save between creating the store file and the seed save leaves that install empty with no sign; seeded rows have random IDs and will duplicate across devices when sync lands (phase B/C needs stable IDs or a de-duplication rule); VoiceOver says 'Add your calendar in Settings' but a tap on the box opens the day screen.
- 2026-11-25T02:31:13Z [li] From task 218's implementer, unexplained: on a brand-new iOS 27.2 simulator ('T218 Test') the StoreKit purchase/restore tests failed, while they pass on iPhone 17 and iPhone 16. They may depend on StoreKit test-environment state left on those two simulators. Find out why before relying on them on a new machine. Also left on this Mac: three simulators the implementer created ('T218 iPhone 17 Pro', 'T218 Test', 'T218 iPhone SE') and an XcodeBuildMCP profile t218.
- 2026-11-27T16:41:20Z [lead] Lead, 2026-11-27, the user's decisions for the items here: (a) a lapsed subscriber MAY change the HUD color (unlock the color block in read-only Settings). (b) The 'can't check' (Unknown) popup gets VIEW SETTINGS, opening the same read-only Settings a lapsed subscriber sees; Free stays popup-only. (c) Item 1 is void: the AI key screen is being removed (task 230); leave the AI section alone here. (d) A tap on 'Add your calendar... ↑' opens Settings for a subscriber and the upgrade popup for anyone else, not the day screen; VoiceOver's label then matches. (e) Starter categories stay. Run after task 229, which works in the same folders.
- 2026-11-27T17:15:51Z [lead] status: backlog → todo
- 2026-11-27T17:15:52Z [implementer-2] status: todo → in-progress — claimed by implementer-2
- 2026-11-27T17:46:58Z [implementer-2] Items (a)-(e): HUD colour usable read-only (usableWhenReadOnly); Unknown popup gets VIEW SETTINGS -> same read-only Settings, Free stays popup-only and Settings goes back to the popup if a read says Free (SettingsGate.leavesSettings); item 1 left alone (AI section untouched); calendar prompt is a button opening SettingsCover (Settings for a subscriber, popup otherwise), VoiceOver label 'Add your calendar in Settings' + hint 'Opens Settings'; starter categories unchanged. Item 3: UpgradeModel patience (5 s): a first read not landed by then shows the Unknown popup (fail closed, no purchase), TRY AGAIN releases busy after patience; read-only Settings on Unknown has its own TRY AGAIN. Item 4: chips, accent field rules and the New events go to face read isEnabled. Item 6: zip prompt -> Settings for a subscriber, ZipCodeSheet for anyone else (SettingsGate.zipPromptRoute). Item 7 (my choice, no user decision): SubscriptionRules.debugGateStanding: settings-sample flags (-debugEvents/-debugSeedLink/-debugFeed/-debugGoogle/-debugGoogleReadOnly plus -debugAI/-debugOpenSettings) give the gate ai unless -debugSubscription names a state; 'live' keeps the real state; gate only, AI search keeps the real model.
- 2026-11-27T17:46:58Z [implementer-2] Item 5: view-wiring tests now read SwiftUI's accessibility tree from a hosted UIWindow (SettingsViewWiringTests, TodayPromptRoutingTests). Without turning AX automation on, the tree is empty in a unit test (tried: zero elements); with _AXSSetAutomationEnabled via dlopen(libAccessibility.dylib) in the test bundle only it works. Colour block isEnabled pass-through: overtaken by (a) (block never disabled in Settings now); VoiceOver write on Lapsed tested through the view instead. New GatedSubscriptionStore tests a cancelled newest read with an older one in flight. Finish check on iOS 18: StoreKitStorefront(finish:) seam, the purchase test records the finished transaction id on every runtime and that an unverified one is never finished.
- 2026-11-27T17:46:58Z [implementer-2] tried: CancellableSubscriptionStore for a per-read cancel test: its onCancel resumes every waiting read, so cancelling one tap also ended the other (test failed); replaced by GatedSubscriptionStore with per-read answer/cancel.
- 2026-11-27T17:51:28Z [lead] Lead, from task 229's review (passed; small additions for this task, same folders): (1) aStaleSubscribedAnswerPastItsExpiryIsLapsed (StoreKitSubscriptionTests.swift:232) failed 1 of 2 runs on iOS 18.3.1 at 014af44; find why and make it robust. (2) currentPurchaseLink() must itself refuse a transaction whose expirationDate is not later than now (StoreKit can stay stale, task 215), with a test using a past-dated purchase. (3) Status entries that disagree on the tier stay 'base' for the AI rule, but nothing may be bought in that state (mayBuy false, no ADD AI SEARCH), so a person holding an active ai entry is not sold it again. (4) refundingTheUpgradeEndsAI should assert Lapsed, not only 'not ai'. The reviewer also notes that task 220's uncommitted edits touch SubscriptionState.swift, SubscriptionStorefront.swift, UpgradeModel.swift, SettingsGate.swift, SettingsCover.swift and SeasignApp.swift, so this task's review must check the hard rule again on those.
- 2026-11-27T18:14:37Z [implementer-2] T218 StoreKit question, found: it is the first StoreKit-test run on a simulator that has never run one, not leftover state on iPhone 17/16. Reproduced on a new iOS 27.2 simulator I created ('T220 Fresh', deleted after): run 1 of StoreKitSubscriptionTests (test-without-building) failed the first 7 purchase tests (gate.state .unknown, offer .unavailable after opened(); log 'Error finishing transaction: StoreKitInternalError.noAccount, environment Sandbox'), then storeKitRestoreFindsASubscription hit its 60 s limit (AppStore.sync waiting on a sandbox account), xcodebuild restarted the process and the remaining 25 passed; run 2 on the same simulator: 32/32 passed. 'T218 Test' (used once by task 218) now passes 2 of 2. Reading: the host app's launch-time StoreKit use (the listener in SeasignApp.start) talks to the Sandbox environment before the first SKTestSession registers the .storekit file with the simulator; later processes see it. Workaround on a new machine or simulator: run the StoreKit suite once and ignore that run, or run the whole suite twice. Not tried: a scheme StoreKit configuration for the test action (ios/project.yml), which may register it before launch.
