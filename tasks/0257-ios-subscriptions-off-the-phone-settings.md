---
id: 257
title: iOS: subscriptions off the phone; Settings open to everyone; Sign in with Apple from Settings
status: todo
owner: 
depends_on: []
created: 2026-12-01T14:28:30Z
updated: 2026-12-01T14:28:30Z
---

## Goal

Follow plans/2026-12-01-free-app-own-ai-key.md, phone item 3. The app is free: remove the Settings gate and popup, the subscription state (Free/Subscribed/Lapsed/Unknown), StoreKit purchase and restore, the purchase link call, the -debugSubscription flag and Debug chips, the lapsed read-only mode, and their tests and the StoreKit test configuration (ios/Seasign/Subscription/*, ios/SeasignTests/Subscription/*; the user approved deleting them); update ios/project.yml and run xcodegen. Every Settings section (calendars, sites, lists, colors, Listen links, AI) is open to everyone. Sign in with Apple is offered in the Account section of Settings to anyone not signed in; sign-out and account deletion stay; sync runs whenever an account is signed in (no entitlement condition) and treats nothing as a lapse. Fresh-install starter content stays. AI search: in this task only replace the subscription condition so the app builds and the existing AI tests are adjusted or removed; task 258 rebuilds AI search on the person's key, so do not restore the key screen here. Do not regenerate the spec or change openapi/ (unused generated operations are fine). Do not change the bundle ID, team, entitlements file or capabilities; if something seems to need that, stop and report. SwiftData changes additive only. Draft any new wording and list every new or changed string in the task notes for the user's approval. Test on the iPhone 17 simulator only (iOS 27.2; unit tests only there, never launch the app on it); screenshots only on the 'T218 Test' simulator (UDID 82EABBFC-8804-41A0-BFCF-11084BC77A82); never touch the iPhone 16 Pro Max.

## Acceptance criteria

- [ ] A fresh install opens every Settings section with no popup; no StoreKit import or product ID remains in ios/Seasign (grep)
- [ ] Not signed in: the Account section offers Sign in with Apple; signed in: sync runs with no subscription state (tests)
- [ ] xcodebuild test on iPhone 17 passes (Test run ... passed, ** TEST SUCCEEDED **, no '✘ Test' lines); screenshots of Settings (top and the Account section) from the T218 Test simulator

## Relevant files

- ios/Seasign/Subscription
- ios/SeasignTests/Subscription
- ios/Seasign/Settings
- ios/Seasign/Account
- ios/Seasign/Sync
- ios/Seasign/SeasignApp.swift
- ios/project.yml

## What's been tried


## Log

- 2026-12-01T14:28:30Z [li] created (todo)
