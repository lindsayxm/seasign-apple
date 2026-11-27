---
id: 239
title: iOS accounts: follow-ups from the task 14 review
status: in-progress
owner: implementer-2
depends_on: []
created: 2026-11-27T21:51:08Z
updated: 2026-11-27T22:43:10Z
---

## Goal

From task 14's review (passed). (1) AccountModel.swift 407-422 and SeasignAPI.deleteAccount: every 503 and a lost answer count as 'unconfirmed', and a 401 on the retry is then read as 'deleted'. But 503 auth_unavailable means the server could not check the session and deleted nothing; followed by a 401 from a session that simply expired, the phone wipes the token and says 'Your account was deleted' while the account and its data remain (the reviewer's probe showed it). Read a later 401 as deleted ONLY after 503 deletion_unavailable or no answer at all; after auth_unavailable a 401 is an ended session. The unconfirmed flag must not carry over to a later, separate tap. (2) 329-331: a revoked or notFound Apple credential calls signOut(), which returns at once while busy, so the token stays until the next foreground; queue it. And on foreground TodayView.swift:178 starts the AI search task while :186 starts the credential check with nothing ordering them: run the credential check first, so a person who revoked Sign in with Apple sends no search. (3) AccountModel.swift:242: drop the retry of a plain 401 at sign-in (it gains nothing and spends the 20-a-minute auth budget); keep the one retry of the fixed 500; test both. (4) A link that answers 400 or 500 is owed and retried on every foreground for ever: back off and stop after a 400. (5) AccountModel.swift:155: after a deletion the sign-in offer stays hidden until relaunch even after a new purchase; a new confirmed purchase should offer it again. (6) If the Keychain refuses to delete the token, do not go on sending with it. (7) An upgrade made in Apple's Manage Subscription sheet never reaches afterPurchase, so it is not linked until another purchase or restore: link when a fresh subscription read shows a transaction or tier different from the one last linked. The hard rule's four conditions and their tests must stay.

## Acceptance criteria

- [ ] Tests for items 1 to 7, each failing without its fix
- [ ] xcodebuild test passes on iPhone 17 / iOS 27.2 and iPhone 16 / iOS 18.3.1

## Relevant files

- ios/Seasign/Account
- ios/Seasign/Today
- ios/Seasign/API
- ios/SeasignTests

## What's been tried


## Log

- 2026-11-27T21:51:08Z [lead] created (todo)
- 2026-11-27T22:21:30Z [implementer-2] status: todo → in-progress — claimed by implementer-2
- 2026-11-27T22:21:30Z [lead] Lead: task 238 is committed (0eb11ec, fb99013, a2407ea) and in review; it changed AccountModel (onSessionStatusChange, the pause of Google push), AISearchModel (a 401 marks the token refused in memory when the Keychain delete fails: item 6 here may be done, check) and TodayView (the scene guard). Add from task 238's report: clear a stored AI 403 (Settings.aiServerRefusalRaw) after a successful subscription link that says the ai tier is active or after a new sign-in, so a person who renewed is not left with AI off until they tap Search now; the server still decides every search. And the rest of TodayView's .task (feed.refresh()) runs unguarded on a background launch: guard it on the scene being active too, unless a background refresh there is intended (say which).
- 2026-11-27T22:43:10Z [implementer-2] Built (ccb7145). (1) SeasignAPI.DeleteAnswer reads the 503 code: deletion_unavailable=.unconfirmed, auth_unavailable=.notChecked, unreadable/unknown=.unclear. AccountModel.deleteAccount keeps two locals per tap: mayHaveDeleted (first answer deletion_unavailable or no answer) and inDoubt; a 401 on the retry = deleted only with mayHaveDeleted; after .unclear the 401 ends the session with the new note signedOutDeletionUnconfirmed; auth_unavailable twice = .unavailable; the deletionUnconfirmed property is gone (nothing carries to a later tap or relaunch). (2) checkAppleSignIn deletes the token at once whatever busy is, then tells the server; performLink ignores an answer that lands after the session ended; ForegroundSteps.run (credential check, Keychain re-read, then AI search beside linkIfDue) used by Today's launch .task and scene-active change. (3) only .failed (500) is retried at sign-in. (4) LinkAnswer.invalidRequest (400) settles like 422; 500/503/429/no answer back off 15 min doubling to 6 h (429 Retry-After if longer) in UserDefaults; Try again and a new purchase do not wait. (5) purchaseCompleted clears deletion. (6) RetiringSessionTokenStore (SessionTokenStores.app, default of AccountModel, AISearchModel, SeasignAPI): a refused delete retires the token by SHA-256 hash in UserDefaults; reads of it answer none for every reader, across relaunches. (7) whenJudged: signed in + Subscribed, a currentPurchaseLink whose transactionID:productID differs from the last settled and last attempted is linked once; failures then use the backoff. Lead's additions: LinkAnswer.linked(aiActive:) and sign-in call onAIRefusalMayBeStale -> AISearchModel.forgetServerRefusal; Today's launch .task returns unless the scene is active (feed included; no background refresh is intended there).
