---
id: 250
title: iOS: Listen screen, Listen section in Settings, podcast player
status: in-progress
owner: implementer-4
depends_on: []
created: 2026-12-01T01:00:40Z
updated: 2026-12-01T02:13:17Z
---

## Goal

Plan: plans/2026-11-30-listen.md items 5 and 6 (item 7, sync, is a later task). After the API task. ListenLink in SwiftData (additive, migration test), starter rows on a fresh install (the lead gives the list), the Listen screen as text-only rows 'name - title' in the v12 style like the publications list, refreshed when the app opens; a YouTube row opens the YouTube or YouTube Music app or the browser; a podcast row plays its newest episode in the app (AVPlayer: play/pause, position, lock-screen controls via MPNowPlayingInfoCenter and MPRemoteCommandCenter). Settings: a Listen section behind the subscription gate like Sites: paste a link, the explanation of the two kinds (wording from the lead), the list with Remove, at most 20. Background audio (UIBackgroundModes audio in ios/project.yml) ONLY if the lead's brief says the user approved it. No AI here.

## Acceptance criteria

- [ ] Tests for the store, the row text, the gate, the player model; a screenshot of Listen and of the Settings section on a test simulator
- [ ] xcodebuild test passes on iPhone 17 / iOS 27.2

## Relevant files

- ios/Seasign/Tabs/ListenView.swift
- ios/Seasign/Settings

## What's been tried

- New test files added after xcodegen generate are silently left out of the test target: a full run (1403 tests) had no Listen suites. Run xcodegen generate again after adding files. Also: other sessions run xcodebuild on the same iPhone 17 simulator; one of this task's runs overlapped and was killed (signal kill) — wait for pgrep -x xcodebuild to be empty right before starting.

## Log

- 2026-12-01T01:00:40Z [li] created (backlog)
- 2026-12-01T01:10:50Z [li] LEAD 2026-11-30, the user's answers (memory/decisions/2026-11-30-user-decisions.md): (1) background audio APPROVED: add UIBackgroundModes audio in ios/project.yml (keep remote-notification) and run xcodegen generate. (2) Starter rows on a fresh install, in this order: podcast StarTalk with Neil deGrasse Tyson (feed https://feeds.simplecast.com/4T39_jAj), YouTube channel The Diary Of A CEO (https://www.youtube.com/@TheDiaryOfACEO/videos; channel ID UCGq-a57w-aPwyi3pW7XLiHw), YouTube Music playlist https://music.youtube.com/playlist?list=PLSGWp60h5B1Y (owner lindsay.making, name hum@n_3l3m3nts). Store their canonical forms and names so the screen shows them before the first refresh. (3) Wording approved, use exactly: section header 'Listen'; 'Paste a link to add it to Listen.'; 'A podcast feed plays inside Seasign, with the screen off too. Paste the show's RSS feed address.'; 'A YouTube channel or playlist shows its newest video or its name and opens in YouTube. Paste the channel's page or the playlist's link.'; at the limit 'Listen holds up to 20 links. Remove one to add another.' Any other line a person sees (errors for a link that cannot be read, player labels) is new wording: keep it short, in the style of the Sites section, and list it in the report for approval. Row text: 'name - title' with a plain hyphen between spaces, text only, no thumbnail. A YouTube Music playlist opens with its music.youtube.com link, a channel row opens the newest video's watch link.
- 2026-12-01T01:29:09Z [li] status: backlog → todo
- 2026-12-01T01:29:09Z [implementer-4] status: todo → in-progress — claimed by implementer-4
- 2026-12-01T01:49:51Z [implementer-4] Structure: ios/Seasign/Listen/ (ListenLink + CachedListenState models, ListenRules pure, ListenAPI extension over SeasignAPI, ListenStore, ListenModel modelled on FeedModel, ListenPlayer over protocols + ListenPlayerSystem AV adapters, ListenPlayerPanel, ListenSettingsSection, ListenWiring, ListenDebug); Tabs/ListenView.swift replaced. Shared files touched minimally: Models.swift (2 models in the schema lists), StarterContent (listenLinks seeded after the existing seeds, +5..+7 ms), SeasignApp (one more Session value, environment), MainTabsView (refresh at launch/foreground while active), TodayView (voice wrapped in ListenPausingListener/Speaker), SettingsGate (addListenLink locked, removeListenLink usable), SettingsView, project.yml (+audio background mode) + regenerated Info.plist. Nothing in Sync/. Starters: fresh install only, like task 218 (existing installs get none). Rows show the STORED name (starter wording or resolve's) + the feed's title. Refresh interval 30 min (server cache). Player never resumes by itself after an interruption.
- 2026-12-01T02:07:51Z [implementer-4] Suite on iPhone 17 / iOS 27.2: one failure not from this task: SessionBearerTests.theListMatchesTheSpecsBearerOperations. openapi/openapi.json (task 249) marks getSyncListenLinks/postSyncListenLinks with bearerAuth; SessionBearer.operations (ios/Seasign/Account/SessionToken.swift) lacks them. Neither input changed here (git diff HEAD~1 -- openapi ios/Seasign/Account is empty). Left for the listen-links sync task (adding the two names). GooglePushTests.theAppAsksForBackgroundPushesButNoPermission updated for the approved audio mode.
- 2026-12-01T02:07:51Z [implementer-4] tried: New test files added after xcodegen generate are silently left out of the test target: a full run (1403 tests) had no Listen suites. Run xcodegen generate again after adding files. Also: other sessions run xcodebuild on the same iPhone 17 simulator; one of this task's runs overlapped and was killed (signal kill) — wait for pgrep -x xcodebuild to be empty right before starting.
- 2026-12-01T02:11:59Z [implementer-4] Final run iPhone 17 / iOS 27.2: Test run with 1439 tests in 147 suites, 1 issue (the bearer list test above, not this task); ListenRulesTests, ListenModelTests, ListenStoreTests, ListenPlayerTests, SettingsGateTests, SettingsViewWiringTests, StarterContentTests, LocalStoreTests pass. Screenshots on T218 Test (82EABBFC): listen-starters.png, listen-player-and-problem.png, settings-listen.png in the session scratchpad. ListenPlayerSystem (AVPlayer, session, now playing, remote commands, notifications) never executed: no real audio played. Commits 08f1b4b, then the stays-paused fix.
- 2026-12-01T02:11:59Z [implementer-4] status: in-progress → review
- 2026-12-01T02:13:17Z [implementer-4] status: review → in-progress
- 2026-12-01T02:13:17Z [implementer-4] LEAD after the implementer's report: before review, a live check. ListenPlayerSystem.swift (AVPlayer, audio session, lock-screen controls) has never run, and no row has been read from the real local API. Run the API locally and the app on the T218 Test simulator, read the three starter rows for real, play StarTalk, and fix what does not work. Also confirm the separator between name and title is a plain hyphen-minus (U+002D) between spaces, as the user wrote it.
