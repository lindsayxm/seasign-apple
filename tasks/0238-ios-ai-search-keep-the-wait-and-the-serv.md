---
id: 238
title: iOS AI search: keep the wait and the server's refusal across launches; wait after 'try later' failures
status: review
owner: implementer-2
depends_on: []
created: 2026-11-27T20:59:47Z
updated: 2026-11-27T22:20:18Z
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

- Pinning the discover guard (SeasignAPI.swift:583) with a session store that answers nil on its first read and a token afterwards: does not work, the test still passed with the guard removed, because without the guard SessionBearer becomes the first reader, gets nil and refuses the same way. Pinned instead with a plain-http server and keyNeedsHTTPS on: only the guard answers signedOut (without it the https check answers unavailable first); mutation-checked.

## Log

- 2026-11-27T20:59:47Z [lead] created (backlog)
- 2026-11-27T21:21:03Z [lead] depends on: #14 → none
- 2026-11-27T21:21:03Z [lead] status: backlog → todo
- 2026-11-27T21:21:03Z [implementer-2] status: todo → in-progress — claimed by implementer-2
- 2026-11-27T21:21:03Z [lead] Lead: task 14 is committed (6d70b83, 71735ff, 137013c, 7361477, a3e1950) and in review; AccountModel is now the only code that changes the session token and a 401 from discover ends the session through it (so item 5 here may already be covered: check). From task 14's implementer, add here: Google push is not tied to a session, so after an ended session a connected Google sets its watch up again at the next open; the plan says the Google Calendar push pauses on lapse: pause the watch while the person is not Subscribed (either tier) and resume on renewal, with tests. Not here: the daily session check for phones that never call a session route (a later task).
- 2026-11-27T21:39:00Z [implementer-2] AI waits: Settings gains aiNextSearchAt (server's wait, never shortened, restored only if ahead and <= 90,000 s), aiServerRefusalRaw (403 kept across relaunches; cleared by a 200 or an answered non-ai read followed by Subscribed/ai, never by a first read after relaunch), aiInvalidRequestHold (400 until the parsed interests change or a 200). Try-later (500/502/503/network): memory-only backoff 15m doubling to 6h cap, reset by a 200; gate notBefore = later of the two waits. 401 with an undeletable token: sessionRefused (memory) reads the session as absent until the Keychain reads empty. Scene: AISearchModel.isAppActive starts false, set from TodayView (onAppear, .task, onChange scenePhase); refreshIfDue returns while false and run re-checks after the subscription read. Item 4: asksConfirmationToTurnOn (not confirmed and precondition ready). Item 3: tests for the discover guard alone (store empty at first read only), fresh read vs access both ways, Keychain attributes via storedAttributes() (synchronizable any).
- 2026-11-27T21:39:00Z [implementer-2] Google push permit (lead's note): GooglePushPermit allowed (Subscribed either tier + session present) / paused (free or lapsed, or session absent: one unwatch when channels may be left, no watch, isLive false) / held (subscription unknown or Keychain unreadable: nothing sent, not even an unwatch). Keeper starts held; SeasignApp.wireGooglePush sets it from the REAL SubscriptionModel and AccountModel.sessionStatus (new onSessionStatusChange from readSession). stopPushAfterSessionEnded now pauses too, so an ended session unwatches once. Consequence: with no ASC product and no session, push is held/paused on every real phone today.
- 2026-11-27T22:13:09Z [implementer-2] tried: Pinning the discover guard (SeasignAPI.swift:583) with a session store that answers nil on its first read and a token afterwards: does not work, the test still passed with the guard removed, because without the guard SessionBearer becomes the first reader, gets nil and refuses the same way. Pinned instead with a plain-http server and keyNeedsHTTPS on: only the guard answers signedOut (without it the https check answers unavailable first); mutation-checked.
- 2026-11-27T22:13:09Z [implementer-2] Review-before-handback fixes: (1) the first push permit is applied without acting (wireGooglePush runs inside App.init; registering for remote notifications there could be lost and then never retried), the relay's launch acts on it; test in the app's order. (2) A stored 403 is now cleared by any answered subscription read that is not the AI tier (free, lapsed, base), so a renewal across a relaunch is not locked out; a read that says the AI tier never clears it. Cold launch checked with a temporary log on both runtimes: setAppActive false (onAppear), false (.task), then true (scene active) and exactly one refreshIfDue with active=true. Mutation checks (each target test fails with the check removed): scene guard, post-read scene check, discover guard, fresh read vs access, refused-session forcing, stored wait restore, retry wait, confirmation rule, permit in sync, refusal persistence, maySend signedIn, Keychain re-read before send, clear on AI tier, no clear on lapse, first permit acting.
- 2026-11-27T22:20:18Z [implementer-2] status: in-progress → review
