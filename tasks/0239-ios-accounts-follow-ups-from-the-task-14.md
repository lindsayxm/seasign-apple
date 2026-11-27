---
id: 239
title: iOS accounts: follow-ups from the task 14 review
status: todo
owner: 
depends_on: []
created: 2026-11-27T21:51:08Z
updated: 2026-11-27T21:51:08Z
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
