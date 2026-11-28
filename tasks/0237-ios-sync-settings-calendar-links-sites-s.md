---
id: 237
title: iOS: sync settings, calendar links, sites, saved items and list items with the server
status: review
owner: implementer-2
depends_on: []
created: 2026-11-27T20:14:24Z
updated: 2026-11-28T00:35:12Z
---

## Goal

After task 14 (sign-in). Read the task 222 and 233 entries in memory/architecture.md and the lead's notes on task 14 about the sync contract. First upload of the phone's data after sign-in, then sync both ways through /v1/sync/*; pause on lapse (403) and resume on renewal; 503 means try later. The phone must: give Site and CalendarLink an updatedAt and keep local tombstones; re-key sites and saved items to the UUIDv5 of their URL (namespace 30e52bf9-b327-4203-8d86-34699adc1d77) with FeedItem.siteID and CachedFeedState; use the fixed IDs and updatedAt 1600000000000 for untouched starter rows; trim fields to the server's caps in UTF-16 units and clean text by the server's hidden-character rule before pushing (one bad row makes a whole push a 400); handle limit_reached (10 calendar links, 50 sites, 500 list items, 1000 saved items); store the cursor exactly as given; after EVERY full pull from cursor 0 drop synced rows the pull did not return. Synced settings are zip, hudHue, hudLightness only. Wipe synced state on sign-out and after account deletion as the plan says.

## Acceptance criteria

- [ ] Tests with a stubbed API: first upload, two-way merge, deletions, reset, limits, a lapse pausing and a renewal resuming
- [ ] xcodebuild test passes on both runtimes

## Relevant files

- ios/Seasign/Sync
- ios/Seasign/Store
- ios/SeasignTests

## What's been tried


## Log

- 2026-11-27T20:14:24Z [lead] created (backlog)
- 2026-11-27T23:27:24Z [lead] status: backlog → todo
- 2026-11-27T23:27:24Z [implementer-2] status: todo → in-progress — claimed by implementer-2
- 2026-11-27T23:27:24Z [lead] Lead: tasks 14, 238 and 239 are committed (239 and 238's rework are in review). Use what exists: AccountModel (session, onSessionStatusChange, ForegroundSteps.run for the order of work on foreground), RetiringSessionTokenStore, SessionBearer (already lists the ten sync operations as bearerAuth), GooglePushPermit as the model for 'allowed / paused / held' (sync gets the same three states: allowed when the real subscription is Subscribed on either tier and a session exists; paused when free, lapsed or signed out; held while unknown), and the scene guard (no sync from a background launch unless you can show it is wanted and safe). Server contract: the task 222 and 233 entries in memory/architecture.md and the notes on task 14. The server caps: saved title 600, source 240, excerpt 1200, notes 4000, category and interest 200, site title 240, site category 100, URLs 2048, list title 1000, calendar name 200 (UTF-16 units), and the hidden-character rule in api/src/routes/sync.ts (hasNoHiddenCharacters): the phone must trim and clean BEFORE pushing or the whole push is a permanent 400. Calendar links are credentials: on the phone they stay where they are today; never log them. AI mode and interests are NOT synced. On account deletion and sign-out: the user has not said whether local data stays; the delete alert already promises 'What is on this iPhone stays', so keep local data and only forget the sync cursors and server IDs state so a later sign-in uploads again.
- 2026-11-28T00:35:12Z [implementer-2] Built (changes 67c29c9, dff07d1, bce3a34; plan phase C item 2): ios/Seasign/Sync/ (SyncRules, SyncModels, SyncRekey, SyncLocal, SyncAPI, SyncEngine). Schema additive: Site.updatedAt?, CalendarLink.updatedAt?, Settings.zipChangedAt/hudHueChangedAt/hudLightnessChangedAt, new models SyncMark and SyncTombstone (user store). Re-keying migration SyncRekey runs every launch from StarterContent.open, idempotent, cache store saved before the user store; tested from a Task236Schema store (nothing orphaned, run twice, run stopped between the stores). Seeds: fixed IDs, created SyncTime.starter+n, changed SyncTime.starter. Engine: permit = GooglePushPermit's rule on the real subscription and the session; foreground only; triggers foreground (60 s gap unless dirty), a save + 3 s (dirty collections only), leaving the foreground with something dirty, permit allowed, link 200; at most 30 requests in any minute, 60 per cycle, 2 s pace after 10; 401 -> AccountModel.sessionDidEnd, 403 -> paused until link/renewal/1 h, 429 -> Retry-After, 503/no answer -> 30 s doubling to 30 min, calendar 503 does not stop the rest, 400 split to isolate the row then held. Full-pull drop only after an unbroken pull from 0; never-synced, dirty and limit-held rows never dropped. forget() on every session end and every new sign-in (AccountModel.onSyncAccountChange) and at launch without a session. SyncExplicitNulls middleware: the generated types omit nil keys, the server requires feedUrl and setting value present. Text cleaned/clipped before push and written back. Limit note shown once per collection until OK (wording for approval). FeedStore.sites()/EventsStore.links() capped at 50/10 so limit-held extras stay stored but unshown. Tests: SyncRulesTests, SyncEngineTests, SyncWiringTests, SyncExplicitNullsOverURLSessionTests (real URLSession, LocalHTTPServer), SyncMigrationTests, over SyncFakeServer (ClientTransport with the server's checks, merge rule, revision cursor, reset, limits, tombstone purge). Full suites at dff07d1 working tree: iPhone 17 / iOS 27.2 'Test run with 1232 tests in 134 suites passed after 111.886 seconds', ** TEST SUCCEEDED **; iPhone 16 / iOS 18.3.1 'Test run with 1232 tests in 134 suites passed after 107.886 seconds', ** TEST SUCCEEDED **; no ✘ Test. Screenshot (iPhone 17, launch args -debugAccount signedIn -debugOpenSettings YES -debugSyncLimit savedItems -debugEvents YES -debugFeed YES, scrolled only): scratchpad t237-limit-note.jpg. Note for reviewers: my first full run (around 16:55) started while another xcodebuild (pid 28576) was alive; it crashed with 'Test crashed with signal kill before establishing connection', so a reviewer's run at that time may have been disturbed too. Not verifiable here: a deployed server (real D1, encryption key, JS Unicode tables vs the Swift port of the hidden-character rule), two real phones, StoreKit renewal on a real product.
- 2026-11-28T00:35:12Z [implementer-2] status: in-progress → review
