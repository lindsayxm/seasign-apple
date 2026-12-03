---
id: 265
title: Reading screen: the close mark stays on screen while a long article scrolls; the phone's sync excerpt cap gets a test
status: review
owner: implementer-1
depends_on: []
created: 2026-12-03T02:40:07Z
updated: 2026-12-03T02:56:44Z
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
- 2026-12-03T02:53:49Z [implementer-1] ReadingView: the close mark moved out of the ScrollView into a band above it (VStack { close row; ScrollView }), the way DayView keeps its header above the day. Same padding as before (28 horizontal, 16 top, -12 trailing on the mark; details still 12 below), so at the top of the page nothing moves; the ScrollView clips at the band's lower edge, so text goes out of sight under the plate and never under or through the mark. Background, statusBarCover and preferredColorScheme now sit on the outer VStack. Added .accessibilityAction(.escape) { dismiss() } on the outer view (iOS 13+, no availability guard needed). No wording changes. One shared ReadingView serves Today, History and Saved, so all three get it; the close tap was exercised from Today.
- 2026-12-03T02:53:49Z [implementer-1] Sync test: SyncRestoreTests.aFeedLengthExcerptIsPushedWhole saves two articles, a 2000-letter excerpt and 2000 x U+1F600 (2000 characters, 4000 UTF-16 units; premises checked: SyncText.clean leaves it unchanged, the phone stores both whole), runs two sync cycles, and expects each server row's excerpt to equal the original and nothing held. Revert experiment: with SyncCaps.savedExcerpt = 1200 the test fails, 2 issues, both 'Expectation failed: pushed == excerpt' at SyncRestoreTests.swift:658 ('Test run with 1 test in 1 suite failed ... with 2 issues', TEST FAILED); restored to 4000 (git diff on SyncRules.swift empty) and it passes ('Test run with 1 test in 1 suite passed').
- 2026-12-03T02:55:06Z [implementer-1] Verified (commit 1a2a48b): xcodebuild test on T218 Test (iOS 27.2): 'Test run with 1371 tests in 154 suites passed after 198.248 seconds.', ** TEST SUCCEEDED ** (1370 before plus the new test). App on T218 Test with -debugFeed YES -debugLongExcerpt YES, opened from Today: long excerpt at the top, in the middle and at the bottom, the close mark in the same place each time with text cut at the band's lower edge, nothing under it; tapping Close at the bottom closed the screen back to Today. Short article ('It's getting too dry...') matches the task 264 shot in layout; the accent is blue here (this simulator's HUD colour setting) where 264's was orange, and the times differ. Screenshots: scratchpad t265-shots/1-long-excerpt-top.png, 2-long-excerpt-middle.png, 3-long-excerpt-bottom.png, 4-short-excerpt.png, 5-after-close-from-bottom.png. Not verified: the VoiceOver escape scrub (VoiceOver does not run in the Simulator); the close from History and Saved (same view, only Today exercised); the iOS 18.3 runtime (only T218 allowed); the top/short comparison is by eye (no image library for a pixel diff). Not changed, possible follow-up: History, Settings (SheetScaffold) and the day screen's own close marks still scroll away with their content where they scroll.
- 2026-12-03T02:55:06Z [implementer-1] status: in-progress → review
- 2026-12-03T02:55:14Z [implementer-1] Correction to the previous note's follow-up line: the day screen already keeps its header (with its close mark) above the day, so it is not affected. The close marks that still scroll away are History's (header inside its ScrollView) and every SheetScaffold page (Settings and the like).
- 2026-12-03T02:56:44Z [implementer-1] On the colour difference in the screenshots: the HUD accent comes from the stored Settings hue on that simulator (HUDAccentRoot, ios/Seasign/Design/HUDAccent.swift) or, in DEBUG, a -debugHue launch argument; it does not follow the scene or the time. My shots were launched with only -debugFeed YES -debugLongExcerpt YES, so they show T218's stored hue (blue); the 264 shots were orange (the default, or another hue at the time). The task 265 diff does not touch the accent.
