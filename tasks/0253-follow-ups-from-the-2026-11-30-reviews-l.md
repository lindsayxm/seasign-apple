---
id: 253
title: Follow-ups from the 2026-11-30 reviews (Listen, voice, tests); checks owed on a real iPhone and on iOS 18
status: backlog
owner: 
depends_on: []
created: 2026-12-01T04:22:44Z
updated: 2026-12-01T04:22:44Z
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
