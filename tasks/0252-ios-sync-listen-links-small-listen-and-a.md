---
id: 252
title: iOS: sync Listen links; small Listen and audio follow-ups
status: review
owner: implementer-4
depends_on: []
created: 2026-12-01T03:09:14Z
updated: 2026-12-01T04:02:27Z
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

- Item 2 screenshot with the software keyboard: XcodeBuildMCP toggle_software_keyboard and toggle_connect_hardware_keyboard on T218 never showed the on-screen keyboard in screenshots (toggled back afterwards); type_text into the field typed nothing until the field was focused with touch, then HID key_sequence typed and Return submitted. The keyboard-covering state itself was not captured.

## Log

- 2026-12-01T03:09:14Z [li] created (backlog)
- 2026-12-01T03:11:01Z [li] LEAD 2026-11-30: (6) from task 241 round 2: an intermittent crash in the test suite (SwiftData fatal error 'model instance was destroyed by calling ModelContext.reset'; stack Site.id <- FeedModel.apply <- FeedModel.refresh <- the Task started in SeasignApp.wireSync's onApplied): a feed refresh started by one test's wiring outlives that test's container. Make that refresh safe when its container is gone or stop it in tests; check whether the same can happen in the app (a refresh outliving a store reset at sign-out or account deletion) and say so. SessionBearer.operations already lists the two listen operations (done in task 241 round 2). Test on iPhone 17 / iOS 27.2 only.
- 2026-12-01T03:11:01Z [li] status: backlog → todo
- 2026-12-01T03:11:01Z [implementer-4] status: todo → in-progress — claimed by implementer-4
- 2026-12-01T03:30:36Z [implementer-4] Item 1 done in 22b853e: SyncTable.listenLinks (cap 20, last in cycleOrder), SyncListenShape (the server's kind/canonical/opensIn shape; host rules left to the server, its 400 holds the row refused), SyncLocal outgoing/take/setTime/remove for ListenLink (opensIn always in the copy as null unless a playlist's, so the echo matches; name trimmed at whole characters to 240 like site titles), SyncAPI get/postSyncListenLinks, SyncLedger.sharedID true for listen links (every removal leaves a tombstone), ListenStore insert/delete record or forget tombstones, ListenModel.reloadFromStore (calls onRemoved for links sync removed) wired in SeasignApp.wireSync onApplied with a refresh; ListenModel.allLinks for Settings with a not-in-use note past 20 (Listen and refresh read the first 20). No SwiftData change. Fake server: listen-links spec + fit rule + refusedPodcastHosts. 16 new tests (SyncListenTests.swift). Full suite iPhone 17: 1472 passed. New wording for approval: SyncWords.limitNote(.listenLinks), SyncWords.tooLong(.listenLinks) (unreachable), ListenModel.notInUseNote.
- 2026-12-01T03:58:48Z [implementer-4] Items 2-6 in 76be6fe (+ a follow-up commit). (3,4) AudioSessionQueue (Voice/AudioSessionQueue.swift): one serial queue off the main thread for every setCategory/setActive (SystemListenAudioSession, new SystemListenerAudio, SystemSpeakerAudio), behind AudioSessionCalls; run() is main-actor so work is queued at the call. SpeechListening.start and SpeakerAudio.activatePlayback are async; the session is marked asked before it is queued so a stop meanwhile queues its deactivation behind it; superseded start/reading goes no further; VoiceEntryModel re-checks its run after start and stops a mic that started for a stopped run; leaving the app while the mic starts now stops the run (only the permission prompt is exempt). (5) TodayActivity.refreshLoopRuns = isShowing && appActive. (2) Return on the Listen field submits (seen on T218 with hardware Return: CHECKING); on focus the section scrolls Add link to the screen middle via SheetScaffold's ScrollViewProxy in \.sheetScroll (DoGetView.reveal approach). (6) Reproduced deterministically (RefreshLifetimeTests: held transport, container released mid-request -> same 'destroyed by ModelContext.reset' trap at Site); fixed by FeedModel/ListenModel/EventsModel/TodayModel keeping context.container alive. In the app the container is made once at launch and never replaced or reset, so it cannot happen there.
- 2026-12-01T03:58:48Z [implementer-4] tried: Item 2 screenshot with the software keyboard: XcodeBuildMCP toggle_software_keyboard and toggle_connect_hardware_keyboard on T218 never showed the on-screen keyboard in screenshots (toggled back afterwards); type_text into the field typed nothing until the field was focused with touch, then HID key_sequence typed and Return submitted. The keyboard-covering state itself was not captured.
- 2026-12-01T04:02:27Z [implementer-4] Follow-up 4824efd: leaving the app while the mic starts stops the run (micStartingRun; only the permission prompt exempt), test leavingTheAppWhileTheMicrophoneStartsStopsIt; probe aLinkRemovedWhileItsFirstPushIsOutIsRemovedOnTheServerToo. Final full suite on iPhone 17 / iOS 27.2: Test run with 1482 tests in 152 suites passed, TEST SUCCEEDED. Screenshots: scratchpad/t252/t252-listen-field-focused-add-link-centred.jpg, t252-listen-return-submits-checking.jpg (T218 Test). Not verified without a phone: Hang Risk gone, the real SystemSpeechListener start path (no on-device recognition in the Simulator), handoff timing, the software keyboard over Add link. Follow-up suggested: wiring tests build FeedModel/EventsModel/TodayModel on the default SeasignAPI() and send real requests.
- 2026-12-01T04:02:27Z [implementer-4] status: in-progress → review
