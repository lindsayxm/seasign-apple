---
id: 265
title: Reading screen: the close mark stays on screen while a long article scrolls; the phone's sync excerpt cap gets a test
status: in-progress
owner: implementer-1
depends_on: []
created: 2026-12-03T02:40:07Z
updated: 2026-12-03T02:40:19Z
---

## Goal

From the task 264 review (2026-12-02). (1) ios/Seasign/Reading/ReadingView.swift is one ScrollView with the close mark at the top, shown as a fullScreenCover, so at the bottom of a 2000-character excerpt the close mark is three screens up and the cover cannot be swiped down. Keep the close mark pinned at the top right while the page scrolls under it, on the same plate colour so text never shows through it, with its position and look at the top of the page unchanged; add the escape accessibility action so VoiceOver's two-finger scrub closes the screen. (2) No test fails if SyncCaps.savedExcerpt in ios/Seasign/Sync/SyncRules.swift goes back to 1200: add a phone sync test that pushes a saved item with a 2000-character excerpt (and one with 2000 emoji, 4000 UTF-16 units) and checks it reaches the fake server whole. No wording changes. Use -debugFeed YES -debugLongExcerpt YES for the long sample.

## Acceptance criteria

- [ ] With a long excerpt scrolled to the bottom the close mark is on screen and closes the reading screen; a screenshot at the bottom shows it, with no text showing through or under it
- [ ] A short article's reading screen looks as before (screenshot compared with the task 264 one)
- [ ] Putting SyncCaps.savedExcerpt back to 1200 makes the new sync test fail (try it, then restore)
- [ ] xcodebuild test passes on the T218 Test simulator (id 82EABBFC-8804-41A0-BFCF-11084BC77A82); screenshots only there

## Relevant files

- ios/Seasign/Reading/ReadingView.swift
- ios/SeasignTests

## What's been tried


## Log

- 2026-12-03T02:40:07Z [li] created (todo)
- 2026-12-03T02:40:19Z [implementer-1] status: todo → in-progress — claimed by implementer-1
