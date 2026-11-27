---
id: 237
title: iOS: sync settings, calendar links, sites, saved items and list items with the server
status: backlog
owner: 
depends_on: []
created: 2026-11-27T20:14:24Z
updated: 2026-11-27T20:14:24Z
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
