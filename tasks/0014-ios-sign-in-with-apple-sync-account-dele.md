---
id: 14
title: iOS: Sign in with Apple, sync, account deletion
status: backlog
owner: 
depends_on: [13, 227, 229, 230]
created: 2026-11-15T22:33:55Z
updated: 2026-11-27T20:11:51Z
---

## Goal

Superseded design: read plans/2026-11-24-account-and-subscription.md (approved 2026-11-24), phase C. Sign in with Apple straight after a successful purchase (never offered without one), the 'account not finished' state, first upload then sync both ways, sync and Google Calendar push paused on lapse, in-app account deletion with the note that it does not cancel the subscription. To be split into smaller tasks when phase C starts. Adding the Sign in with Apple and In-App Purchase capabilities needs the user's approval first.

## Acceptance criteria

- [ ] Signed-out use is unchanged
- [ ] After sign-in, local data appears in D1 and changes sync both ways
- [ ] Account deletion removes server data and signs out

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
