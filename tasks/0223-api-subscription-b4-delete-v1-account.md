---
id: 223
title: API subscription B4: DELETE /v1/account
status: review
owner: implementer-1
depends_on: []
created: 2026-11-25T02:31:50Z
updated: 2026-11-27T19:07:37Z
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
- 2026-11-27T19:03:45Z [implementer-1] Built DELETE /v1/account (src/routes/account.ts), commits 41e4ada and b298f8d. Session-only (no entitlement). One D1 batch: AI-use marks first, this phone's calendar_channels (X-Device-Token), DELETE user (cascade, account in the same statement), then the ten user_id tables again as a backstop. Revocation after commit (src/lib/apple-revoke.ts: /auth/token with the X-Apple-Authorization-Code, id_token sub and aud must match, then /auth/revoke of the refresh token); Google channels.stop with X-Google-Token. Answer {deleted, appleAccessRevoked, subscriptionMayRenew}. Rate limit RATE_LIMIT_ACCOUNT ns 19015 5/60. Migration 0008 ai_search_marks (applied locally). Secrets APPLE_SIGN_IN_KEY, APPLE_SIGN_IN_KEY_ID, APPLE_SIGN_IN_TEAM_ID in env.d.ts; placeholders added to api/.env.example with the Edit tool, NOT committed (lead to commit).
- 2026-11-27T19:03:45Z [implementer-1] Departures from the lead's decision 3: verification marks are KEPT (they hold no user ID, only a token hash, and deleting them would let a replayed identity token recreate the account, task 226). Optional inputs are headers, not a DELETE body (Swift generator and OpenAPI 3.0.3 do not define a DELETE body); malformed ones are ignored, never a 400. Decision 4: the mark is an HMAC keyed from BETTER_AUTH_SECRET rather than a plain SHA-256 (transaction IDs are guessable digits); discover.ts got one check after the gate (429 daily_limit_reached, 503 on D1 error, no Anthropic call). A released day counts as used.
- 2026-11-27T19:03:45Z [implementer-1] Spec change for task 230 (openapi.json not written, decision 5): new operation deleteAccount, DELETE /v1/account, security bearerAuth, header params x-apple-authorization-code, x-device-token, x-google-token (all optional strings); 200 AccountDeleted {deleted, appleAccessRevoked, subscriptionMayRenew}; 401/429/500/503 AccountError {error: unauthorized|rate_limited|internal_error|auth_unavailable|deletion_unavailable, message}. Checked in memory with app.getOpenAPIDocument.
- 2026-11-27T19:03:45Z [implementer-1] Verified: npm test 28 files, 2375 tests; one timing failure in rate-limit.test.ts (google real binding, 30 s timeout under load), which passed alone (112/112). npx tsc --noEmit clean. test/account.test.ts 23 tests. Not verified: real Apple revocation (needs the key, the App ID with Sign in with Apple, a device); iOS build not run (no iOS change, spec not regenerated).
- 2026-11-27T19:07:37Z [implementer-1] Rework after self-review (commit after b298f8d): the route now declares 400 invalid_request (app.ts body cap, before the session check; a small body is ignored) and AccountError includes invalid_request; tests for the cap and for no-store on 401 and 503. Spec change line for task 230 therefore: AccountError codes invalid_request, unauthorized, rate_limited, internal_error, auth_unavailable, deletion_unavailable; responses 200, 400, 401, 429, 500, 503. Full run after the change: npm test 28 files passed, 2377 tests passed; npx tsc --noEmit exit 0. openapi/openapi.json is modified in the working tree by someone else; task 230 should regenerate after this task's commits. api/.env.example placeholders (APPLE_SIGN_IN_KEY, APPLE_SIGN_IN_KEY_ID, APPLE_SIGN_IN_TEAM_ID) are uncommitted for the lead.
- 2026-11-27T19:07:37Z [implementer-1] status: in-progress → review
