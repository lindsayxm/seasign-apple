---
id: 250
title: iOS: Listen screen, Listen section in Settings, podcast player
status: backlog
owner: 
depends_on: []
created: 2026-12-01T01:00:40Z
updated: 2026-12-01T01:00:40Z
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


## Log

- 2026-12-01T01:00:40Z [li] created (backlog)
