---
id: 260
title: iOS: an account before changing settings: first-open sign-in prompt with Not now, Settings locked without a session (zip free)
status: in-progress
owner: implementer-2
depends_on: [258]
created: 2026-12-01T15:44:52Z
updated: 2026-12-01T16:26:40Z
---

## Goal

Follow the section 'Added later on 2026-12-01' of plans/2026-12-01-free-app-own-ai-key.md and memory/decisions/2026-12-01-free-app-own-ai-key.md. On first open the app shows a prompt to create an account with Sign in with Apple and a 'Not now' button; shown once per install (additive stored flag), never over a signed-in session. Without a present session: Today shows as it is (starter content on a fresh install, the person's own data otherwise), the zip code can be set, and every way into changing settings (the settings button, 'Add your calendar', the day screen's ways in, the Listen and AI sections) shows the sign-in prompt instead; with the session unknown (Keychain not readable yet) nothing opens and nothing is lost. After sign-in Settings opens with everything available. Signing out or an ended session: data stays and keeps showing, Settings locks again, AI search does not run (task 258 already ties AI search to a session). Account deletion keeps working from inside Settings and afterwards the lock applies. The old gate is the reference for the shape, not the content: git show 88413f9^:ios/Seasign/Subscription/SettingsGate.swift and SettingsCover.swift; no purchase, price, restore or subscription words. Keep the Account section inside Settings (sign out, delete). Sync, SyncOwner, wipeOwed and the second-account merge rules must not change. No change to bundle ID, team, entitlements or capabilities. SwiftData additive only. Draft the prompt's wording in the app's plain style and list every new string in the task notes for the user's approval. Test on the iPhone 17 simulator only (unit tests only, never launch the app there); screenshots only on the 'T218 Test' simulator (UDID 82EABBFC-8804-41A0-BFCF-11084BC77A82); never touch the iPhone 16 Pro Max.

## Acceptance criteria

- [ ] Fresh install: the sign-in prompt shows once; Not now leaves Today usable with starter content and the zip code settable (tests)
- [ ] No session: no path opens Settings beyond the zip code, and each shows the sign-in prompt; session present: Settings opens fully; signed out again: data still shown, Settings locked, no AI search sent (tests)
- [ ] xcodebuild test on iPhone 17 passes (Test run ... passed, ** TEST SUCCEEDED **, no '✘ Test' lines); screenshots of the first-open prompt, the prompt from the settings button, and Settings after sign-in from the T218 Test simulator

## Relevant files

- ios/Seasign/Settings
- ios/Seasign/Account
- ios/Seasign/Today
- ios/Seasign/Tabs
- ios/Seasign/SeasignApp.swift
- ios/SeasignTests

## What's been tried


## Log

- 2026-12-01T15:44:52Z [li] created (todo)
- 2026-12-01T16:26:40Z [implementer-2] status: todo → in-progress — claimed by implementer-2
