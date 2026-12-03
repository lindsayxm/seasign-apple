---
id: 253
title: Follow-ups from the 2026-11-30 reviews (Listen, voice, tests); checks owed on a real iPhone and on iOS 18
status: backlog
owner: 
depends_on: []
created: 2026-12-01T04:22:44Z
updated: 2026-12-03T03:15:00Z
---

## Goal

Small items, none blocks. (1) Unit test for the stop-while-starting logic in SystemSpeechListener (ios/Seasign/Voice/SystemSpeech.swift:126-149): the SFSpeechRecognizer check runs before the injected audio, so it is only tested through a fake listener. (2) While the microphone is starting, a tap is dropped and the mic button looks idle (VoiceEntryModel.swift:139, DayView.swift:279-281): show a starting state. (3) If sync moves a playing episode's link past the first 20, the episode keeps playing (ListenModel.reloadFromStore only stops removed links). (4) ListenModel.holds treats podcast addresses differing only in letter case as one feed while the sync ID comes from the exact string: check what resolve returns and make the two agree. (5) The wiring tests in SyncTests and the Round 3/4/Rework suites build FeedModel, EventsModel and TodayModel on the default SeasignAPI(), so they send real requests to localhost: give them offline stubs. (6) The phone carries updatedAt from a stale push answer and does not use it. (7) Server: a sync pause switch outside D1 for restores; clearing entitlements.confirmed_at after a restore (memory/notes/sync-restore-runbook.md; the user's decision). (8) Owed runs: the full iOS suite on iPhone 16 / iOS 18.3.1 (skipped on 2026-11-30 at the user's instruction; NotesEditorTests and the Listen player's iOS 18 interruption branch matter most). (9) Owed on a real iPhone: a podcast with the screen locked and the lock-screen controls, a call interrupting, headphones unplugged, the YouTube and YouTube Music apps opening, adding an event by voice after the audio-session change (and with a podcast playing), the keyboard not covering Add link in Settings > Listen.

## Acceptance criteria

- [ ] Each code item fixed with a test, or noted as decided against
- [ ] The iOS 18.3.1 run and the iPhone checks recorded

## Relevant files


## What's been tried


## Log

- 2026-12-01T04:22:44Z [li] created (backlog)
- 2026-12-01T17:21:01Z [li] from the task 260 review (2026-12-01), all low: L1 the Account section's sign-in branch is unreachable now (AccountSettingsSection.swift 31-32) and AccountWords.setupLine shows nowhere: remove the dead branch. L2 on-disappear writes run when Settings locks (AISettingsSection.swift 99-100 commitInterests, HUDColourSettingsSection.swift 374): an interests field cleared mid-edit when a 401 arrives is stored empty and flips the synced mode. L3 requests in flight complete after the lock (Google connect, calendar link, site, Listen link). L4 VoiceOver hints 'Opens Settings' on the calendar and follow-sites prompts are wrong when signed out (EventsColumn.swift 105, HeadlinesColumn.swift 66); the Apple button's hint repeats the note above it. L5 bare setProvider changes memory when its save fails (AISearchModel.swift near 372). L6 test gaps: no positive control in anEndedSessionLocksSettingsWithItsNote, no hosted Today test from signed in to signed out, no lock while an alert is open. Also still owed: one real search with a real Anthropic key and one with a real OpenAI key (the OpenAI answer format is checked against the docs only), and saving a key on screen.
- 2026-12-03T01:20:14Z [li] Low findings from the task 263 review (2026-12-02), not fixed: api/test/sites.test.ts has no look-alike host that merely ends in arxiv.org (a suffix match would pass) and tests the fallback only with a 503; the arXiv feed attempt gets the full 6 s FEED_CHECK_BUDGET_MS before the 8 s page read (about 14 s worst case, a 3 s budget would be tidier); the feedUrl description in api/src/routes/sites.ts does not mention a feed the server builds itself (changing it needs a spec and client regeneration).
- 2026-12-03T01:53:51Z [li] From the task 264 review (2026-12-02), not fixed: (medium, test gap) no test fails if SyncCaps.savedExcerpt in ios/Seasign/Sync/SyncRules.swift goes back to 1200; add a phone sync test that pushes a 2000-character excerpt and checks it reaches the server whole. (low) On a long article the close mark scrolls off the top of the reading screen and the cover cannot be swiped down; pinning the close mark waits for the user's answer. (low) SiteText.clean cuts mid-word where the server cuts on a word. (info) An old build on another phone trims synced excerpts back to 1200 units.
- 2026-12-03T03:15:00Z [li] From task 265 (2026-12-02), still unverified by anyone: VoiceOver's two-finger scrub closing the reading screen (the escape action is on the outer view, ReadingView.swift:55; needs a real iPhone); the reading screen opened from History and Saved; any run on iOS 18.3.1. Not done: History's close mark and the SheetScaffold pages (Settings) still scroll their close mark away on long content; waits for the user's say.
