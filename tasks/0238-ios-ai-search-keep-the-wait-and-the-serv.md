---
id: 238
title: iOS AI search: keep the wait and the server's refusal across launches; wait after 'try later' failures
status: backlog
owner: 
depends_on: [14]
created: 2026-11-27T20:59:47Z
updated: 2026-11-27T20:59:47Z
---

## Goal

From task 230's review (passed; this must land before a session token can exist on a real phone, so it runs straight after task 14). (1) AISearchModel keeps nextSearchAt and serverRefusal in memory only (AISearchModel.swift 66-69) and sets no wait after 400, 500, 502, 503 or a network failure (the default at line 346). Measured by the reviewer: after a 200 two relaunches made 3 requests; after a 403 a relaunch sent again; after 400/500/502/503 five automatic triggers sent five requests. Each costs the server a session read, the AI gate (which may ask Apple) and a database write, and a 400 would repeat on every foreground for good. Store the UTC day of the last answered search (or the next-search time) and the 403 refusal in the local store so a relaunch sends nothing; add a wait with backoff after 'try later' failures (never shown as a lapse) and stop automatic retries after a 400 until the interests change. The person's own SEARCH NOW may still try. After a 403 and a relaunch AI must not show as active while the stored problem says the subscription is not active. Correct the comments that say 'at no cost' (AISearchModel.swift 32-33, AIRules.swift 444-446, architecture.md task 230 entry). (2) TodayView.swift 104-113: the .task that triggers an automatic search does not check that the scene is active, and the app has the remote-notification background mode; make sure a background push launch can never trigger a search, with a test or a clear reason. (3) Pin with tests: the guard at SeasignAPI.swift:583 on its own; that run uses the return value of subscription.refresh(), not subscription.access; the session token's Keychain attributes (this device only, not synchronizable), as Google's token has. (4) With no interests the confirmation alert must not show (AISettingsSection.swift 40). (5) If deleting the token after a 401 fails, do not send again on every trigger. The hard rule's four conditions and their tests must stay.

## Acceptance criteria

- [ ] Tests: no automatic request after a relaunch on the same UTC day, after a 403, or inside the wait after a failure; a background launch triggers nothing; items 3 to 5
- [ ] xcodebuild test passes on iPhone 17 / iOS 27.2 and iPhone 16 / iOS 18.3.1

## Relevant files

- ios/Seasign/AISearch
- ios/Seasign/Today
- ios/Seasign/Account
- ios/SeasignTests

## What's been tried


## Log

- 2026-11-27T20:59:47Z [lead] created (backlog)
