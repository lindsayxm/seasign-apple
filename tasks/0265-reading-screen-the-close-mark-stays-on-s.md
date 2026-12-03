---
id: 265
title: Reading screen: the close mark stays on screen while a long article scrolls; the phone's sync excerpt cap gets a test
status: done
owner: implementer-1
depends_on: []
created: 2026-12-03T02:40:07Z
updated: 2026-12-03T03:15:00Z
---

## Goal

From the task 264 review (2026-12-02). (1) ios/Seasign/Reading/ReadingView.swift is one ScrollView with the close mark at the top, shown as a fullScreenCover, so at the bottom of a 2000-character excerpt the close mark is three screens up and the cover cannot be swiped down. Keep the close mark pinned at the top right while the page scrolls under it, on the same plate colour so text never shows through it, with its position and look at the top of the page unchanged; add the escape accessibility action so VoiceOver's two-finger scrub closes the screen. (2) No test fails if SyncCaps.savedExcerpt in ios/Seasign/Sync/SyncRules.swift goes back to 1200: add a phone sync test that pushes a saved item with a 2000-character excerpt (and one with 2000 emoji, 4000 UTF-16 units) and checks it reaches the fake server whole. No wording changes. Use -debugFeed YES -debugLongExcerpt YES for the long sample.

## Acceptance criteria

- [x] With a long excerpt scrolled to the bottom the close mark is on screen and closes the reading screen; a screenshot at the bottom shows it, with no text showing through or under it
- [x] A short article's reading screen looks as before (screenshot compared with the task 264 one)
- [x] Putting SyncCaps.savedExcerpt back to 1200 makes the new sync test fail (try it, then restore)
- [x] xcodebuild test passes on the T218 Test simulator (id 82EABBFC-8804-41A0-BFCF-11084BC77A82); screenshots only there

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
- 2026-12-03T03:12:36Z [implementer-1] criterion 1 met: With a long excerpt scrolled to the bottom the close mark is on screen and closes the reading screen; a screenshot at the bottom shows it, with no text showing through or under it
- 2026-12-03T03:12:36Z [implementer-1] criterion 2 met: A short article's reading screen looks as before (screenshot compared with the task 264 one)
- 2026-12-03T03:12:37Z [implementer-1] criterion 3 met: Putting SyncCaps.savedExcerpt back to 1200 makes the new sync test fail (try it, then restore)
- 2026-12-03T03:12:37Z [implementer-1] criterion 4 met: xcodebuild test passes on the T218 Test simulator (id 82EABBFC-8804-41A0-BFCF-11084BC77A82); screenshots only there
- 2026-12-03T03:12:47Z [implementer-1] review: pass. On my own export of 1a2a48b and T218 Test (iOS 27.2): full xcodebuild test 'Test run with 1371 tests in 154 suites passed after 197.086 seconds.' ** TEST SUCCEEDED **. C1: installed that build, opened the long excerpt from Today (-debugFeed YES -debugLongExcerpt YES), scrolled to the bottom: the close mark is on screen and no text sits under or through it; tapping it went back to Today. C2: an ink-mask diff of the task 264 and 265 shots (short article, and the long article's top, including my own top shot) puts every ink band on the same pixel row; the only differences are the clock, the published time and the accent hue. The accent comes from HUDAccentRoot (stored Settings hue or -debugHue), which the diff does not touch. C3: with SyncCaps.savedExcerpt = 1200 only the new test ran and failed: 'Test run with 1 test in 1 suite failed after 0.485 seconds with 2 issues.' (both 'pushed == excerpt' at SyncRestoreTests.swift:658). Restored the file (identical to the commit's copy) and it passed: 'Test run with 1 test in 1 suite passed after 0.324 seconds.' The test cannot pass for the wrong reason: #require fails on a missing server row, the premises check the save path and SyncText.clean, and the fake server takes text up to 4000 UTF-16 units without clipping. Only the emoji case pins the cap at exactly 4000. At accessibility-XXXL text the band stays about 60 pt (CloseMark is a fixed 44x44 with a 20 pt glyph) and the page scrolls to the link; the text size was put back to large afterwards. The build compiles against the iOS 18 deployment target and the diff uses no newer API. Not verified: the VoiceOver escape scrub (axe cannot see this app's full-screen covers, so the accessibility tree of the cover could not be checked either); opening from History and Saved (same view, checked by reading the code only); the iOS 18.3 runtime. Minor: a line of text is cut sharply at the band's lower edge while scrolling (cosmetic). The task 264 shot 3-long-excerpt-bottom-link.png is byte-identical to its 2-middle shot, so there is no 264 baseline for the bottom.
- 2026-12-03T03:14:30Z [implementer-1] review addendum: control check for the axe claim. Launched with -debugOpenDay YES: the screenshot shows the day screen cover, and axe describe-ui still returned Today's tree. The day screen is not touched by this diff, so axe not seeing full-screen covers is a limit of the tool, not a regression from the escape action. Deployment target confirmed in ios/project.yml (iOS 18.0).
- 2026-12-03T03:15:00Z [implementer-1] status: review → done
