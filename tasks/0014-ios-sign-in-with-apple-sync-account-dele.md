---
id: 14
title: iOS: Sign in with Apple, linking the purchase, sign-out and account deletion
status: in-progress
owner: implementer-2
depends_on: []
created: 2026-11-15T22:33:55Z
updated: 2026-11-27T20:39:20Z
---

## Goal

Read plans/2026-11-24-account-and-subscription.md (phase C, 'The upgrade flow' and the states table), plans/2026-11-27-two-tiers-and-own-ai-key.md and memory/decisions/2026-11-27-user-decisions.md, then EVERY lead note in this task's log: they carry the server's contract (single-use identity tokens and token_used, the fixed 500 that allows one retry with the same token, 503 means try again and never signed out, only 401 ends the session, the link route's answers, the delete route's headers and answers, always send X-Device-Token, unwatch on 401). This task is sign-in, linking and account deletion on the phone; syncing data is a separate task that follows. (1) Capabilities: add Sign in with Apple (and In-App Purchase if the project needs an entry) in ios/project.yml and the entitlements file, then xcodegen; the user approved this on 2026-11-27. (2) Sign in with Apple is offered straight after a successful purchase and from a 'Finish setting up your account' row at the top of Settings while a Subscribed person has no session; never offered without a subscription. Send a random nonce. The identity token goes to the API's sign-in route (read api/src/routes/auth.ts and api/src/auth.ts for the exact path, body and the set-auth-token header; these routes are not in the OpenAPI spec, so call them with URLSession through one small client); the bearer goes into the Keychain store that task 230 built (ios/Seasign/Account/SessionToken.swift). (3) After sign-in, and again after any purchase, upgrade or restore while signed in, call POST /v1/subscription/link with the transaction ID and purchase token from currentPurchaseLink() (task 229); handle 200, 409 already_linked (tell the person this subscription belongs to another Seasign account), 422, 429, 503. (4) AI search now has its session: confirm the hard rule still needs Subscribed, tier ai, a token and the confirmation, and that signing out or a 401 stops it. (5) Account deletion in Settings (Subscription section, visible only when signed in): confirm, ask Sign in with Apple once more for a fresh authorization code, DELETE /v1/account with the three headers, then wipe the session token; show how to remove Seasign under Settings > Apple Account > Sign in with Apple when appleAccessRevoked is false, and point to Manage Subscription when subscriptionMayRenew is true (deleting does not cancel the subscription). A sign-out row too. (6) Regenerate the spec first if api/ has route changes committed since task 230 (generate from a clean export of HEAD, as task 230's notes describe). AuthenticationServices cannot run in unit tests: put it behind a small protocol and test the flow with a fake.

## Acceptance criteria

Signed-out and free use is unchanged; Sign in with Apple is never offered without a subscription (tests)
Tests with a fake Apple sheet and a stubbed API: sign-in stores the bearer; token_used is not retried; a 500 is retried once with the same token; 503 keeps the session; 401 ends it; link is called after sign-in and after an upgrade; each link answer is handled; deletion sends the code and device token, wipes the token on success and on a 401 after a 503
The hard rule: no discover request without Subscribed, tier ai, a session token and the confirmation; a test for each still fails when its check is removed
Screenshots (iPhone 17, launch arguments only): the 'Finish setting up your account' row, the signed-in Subscription section with Delete account, the deletion confirmation
xcodebuild test passes on iPhone 17 / iOS 27.2 and iPhone 16 / iOS 18.3.1

## Relevant files

- ios/Seasign/Auth/
- ios/Seasign/Sync/

## What's been tried


## Log

- 2026-11-15T22:33:55Z [li] created (backlog)
- 2026-11-24T15:55:23Z [li] Lead 2026-11-24: design replaced by plans/2026-11-24-account-and-subscription.md once the user approves it (sign-in joined to the purchase; no free optional sign-in). Do not start from the old goal.
- 2026-11-24T19:05:41Z [li] edited section: Goal
- 2026-11-27T16:41:19Z [lead] depends on: #13 → #13, #227, #229
- 2026-11-27T16:41:20Z [lead] Lead, 2026-11-27: the user approved adding the Sign in with Apple and In-App Purchase capabilities (ios/project.yml, then xcodegen). After sign-in the phone calls POST /v1/subscription/link with the transaction ID and the purchase token (task 229 provides them). Sessions last 90 days. Account deletion asks for Sign in with Apple once more and sends the authorization code (task 223). See plans/2026-11-27-two-tiers-and-own-ai-key.md.
- 2026-11-27T16:57:00Z [lead] Lead, from task 226: each Apple identity token signs in ONCE. A second sign-in with the same token answers 401 {error:"token_used"}. The phone must ask Apple for a new token if its sign-in answer was lost, must never retry a token_used, may retry once on other 401/500, and should send a random nonce. Recheck the shared 20-a-minute /api/auth budget once the phone's calls exist.
- 2026-11-27T17:05:38Z [lead] Lead, from task 227: the generated Swift client ignores the spec's bearerAuth scheme, so the app needs a client middleware that adds the session's bearer token. POST /v1/subscription/link answers {linked, active, tier, state, expiresAt, environment}; refusals are 422 not_linkable, 409 already_linked, 503 verification_unavailable.
- 2026-11-27T17:27:43Z [lead] Lead, from task 226's rework: a 503 {error:"auth_unavailable"} from any session route means try again later, NOT signed out; only a 401 ends the session on the phone.
- 2026-11-27T18:16:26Z [lead] depends on: #13, #227, #229 → #13, #227, #229, #230
- 2026-11-27T19:07:49Z [lead] Lead, from task 222 and its review (sync contract for the phone): after EVERY full pull from cursor "0" (not only on reset) drop synced rows the pull did not return; store the cursor exactly as given. Sites and saved items must use UUIDv5 IDs of their URL (namespace 30e52bf9-b327-4203-8d86-34699adc1d77), so re-key existing rows and FeedItem.siteID / CachedFeedState with them; starter list items have fixed IDs and updatedAt 1600000000000 (see the task 222 entry in memory/architecture.md). Site and CalendarLink need updatedAt and local tombstones. Server limits: 10 calendar links, 50 sites, 500 list items, 1000 saved items, and field caps; cap fields before pushing (one bad row makes the whole push a 400) and handle limit_reached. Synced settings are zip, hudHue, hudLightness only; AI mode and interests are NOT synced (the user has not decided).
- 2026-11-27T19:08:19Z [lead] Lead, from task 223 (account deletion; regenerate the spec first, it gains deleteAccount): DELETE /v1/account takes three optional headers: X-Apple-Authorization-Code (ask Sign in with Apple once more), X-Device-Token, X-Google-Token. Answer {deleted, appleAccessRevoked, subscriptionMayRenew}. A 401 after a delete attempt means deleted. When appleAccessRevoked is false show how to remove Seasign under Settings > Apple Account > Sign in with Apple; when subscriptionMayRenew is true point to Manage Subscriptions. After deletion wipe the session token and the synced state on the phone.
- 2026-11-27T19:23:31Z [lead] Lead, from task 223's review: the phone should ALWAYS send X-Device-Token with the delete (otherwise this phone's Google watch channels survive up to 7 days and Google keeps notifying). Channels of the account's OTHER phones cannot be found by the server: each phone must call /v1/google/unwatch when it learns it is signed out (a 401). A 503 from delete may follow a deletion that did commit: retry, and read a 401 on the retry as deleted.
- 2026-11-27T20:11:51Z [lead] Lead, from task 236: a sign-in that answers 500 internal_error left the identity token unused: retry once with the SAME token. get-session answers 503 (try again), never 500.
- 2026-11-27T20:14:24Z [lead] edited section: Goal
- 2026-11-27T20:14:24Z [lead] edited section: Acceptance criteria
- 2026-11-27T20:14:24Z [lead] depends on: #13, #227, #229, #230 → none
- 2026-11-27T20:14:24Z [lead] title: "iOS: Sign in with Apple, sync, account deletion" → "iOS: Sign in with Apple, linking the purchase, sign-out and account deletion"
- 2026-11-27T20:14:24Z [lead] status: backlog → todo
- 2026-11-27T20:14:25Z [implementer-2] status: todo → in-progress — claimed by implementer-2
- 2026-11-27T20:16:24Z [implementer-2] Spec: git archive of HEAD's api/ and openapi/ into the scratchpad (node_modules symlinked), npm run openapi there: the result is byte-identical to openapi/openapi.json (api/ changes since 7b585a2 are 233/236, no route schema change). Nothing changed.
- 2026-11-27T20:39:20Z [lead] Lead, from task 220's re-review (passed; one small addition for this task, which works in UpgradeModel): a TRY AGAIN read that never returns blocks buying for the rest of the app session (rereadsInFlight only goes down when that call returns), even after a later read comes back Free, while SUBSCRIBE stays visible and a tap does nothing. Let any newer read that lands clear the block for older reads, keeping the rule that nothing is bought while the newest re-read is in flight; test it. Also: theListenerFinishesTransactions (StoreKitSubscriptionTests.swift:379) still relies on StoreKit's unfinished list on iOS 26+, the list that misbehaved; give it the same finish seam if that is simple.
