---
id: 223
title: API subscription B4: DELETE /v1/account
status: in-progress
owner: implementer-1
depends_on: []
created: 2026-11-25T02:31:50Z
updated: 2026-11-27T18:46:48Z
---

## Goal

Read plans/2026-11-24-account-and-subscription.md (phase B), memory/decisions/2026-11-24-subscription-gate-and-ai-lapse-rule.md and memory/notes/2026-11-24-storekit-research.md first. Removes every row of the signed-in user (auth, entitlement, sync tables, push channels tied to the account) and ends the session; the reply tells the phone the Apple subscription itself is cancelled in the App Store, not here. App Store rule 5.1.1(v).

## Acceptance criteria

- [ ] Test: after the delete no table holds a row for that user and another user's rows are untouched
- [ ] npm test and npx tsc --noEmit pass; spec and client regenerated; iOS builds

## Relevant files

- api/src/routes
- api/test
- openapi

## What's been tried


## Log

- 2026-11-25T02:31:50Z [li] created (backlog)
- 2026-11-27T16:41:20Z [lead] Lead, 2026-11-27, the user's decision: account deletion also revokes Sign in with Apple access. The phone sends a fresh Apple authorization code with the delete request (it asks for Sign in with Apple once more); the Worker exchanges it and calls Apple's revoke endpoint with a client secret signed by a Sign in with Apple key (secrets set by the user; missing secrets: decide with the lead whether deletion proceeds). Deleting the account's rows must not leave a user row without its account row (task 13 invariant).
- 2026-11-27T18:29:07Z [lead] Lead, from task 224's review: deleting a user cascades its ai_searches rows; if the same Apple subscription is then linked to a new account, that account gets a fresh AI search the same day. Keep the day's use across deletion (for example a row keyed by a hash of the original transaction ID and the day, kept a few days), so delete-and-relink cannot repeat searches. Also: entitlements rows cascade on delete, so a deleted account's subscription can be linked again by the same person; that is intended.
- 2026-11-27T18:46:48Z [lead] depends on: #222 → none
- 2026-11-27T18:46:48Z [lead] Lead: read plans/2026-11-27-two-tiers-and-own-ai-key.md and memory/decisions/2026-11-27-user-decisions.md. Decisions for this task: (1) Deleting the person's data ALWAYS proceeds once the session is valid; it needs no active entitlement (a lapsed or free-again person must be able to delete). (2) Revoking Sign in with Apple is attempted with the fresh authorization code the phone sends; if the code is absent, the Sign in with Apple secrets are missing, or Apple fails, the account is still deleted and the answer says appleAccessRevoked: false so the phone can show how to remove Seasign under Settings > Apple Account > Sign in with Apple. Secrets (the Sign in with Apple key, key ID, team ID; names in env.d.ts, placeholders in the example environment file edited with the Edit tool and reported to the lead) are set by the user. (3) What is deleted: user, account, sessions, verification marks of that user, entitlements, sync rows, ai_searches, Google watch channels (calendar_channels) of that user, with the watch stopped at Google if a token is given; check every table in schema.ts. (4) Keep, for a few days only, the day's AI-search use keyed by a hash of the original transaction ID, so delete-and-relink cannot repeat a search the same day (see the earlier note). (5) Do NOT write openapi/openapi.json (task 230 regenerates); list the spec change in your notes. (6) The subscription itself is Apple's: deletion does not cancel it; the answer should let the phone tell the person to cancel in Manage Subscription.
- 2026-11-27T18:46:48Z [lead] status: backlog → todo
- 2026-11-27T18:46:48Z [implementer-1] status: todo → in-progress — claimed by implementer-1
