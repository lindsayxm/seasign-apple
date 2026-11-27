---
id: 234
title: API accounts: follow-ups from the task 223 review
status: done
owner: implementer-4
depends_on: []
created: 2026-11-27T19:23:31Z
updated: 2026-11-27T19:59:16Z
---

## Goal

From task 223's review (passed). (1) api/src/lib/apple-revoke.ts readCapped (lines 86-117, called at 179 and 209) takes no abort signal, so the 8 s deadline covers the fetch but not the body read: with a token answer whose body never ends, DELETE /v1/account did not answer (the account was already deleted). Pass the controller's signal and cancel the reader on abort, as google.ts and llm/http.ts do; test with a body that never ends. Consider not making the 200 wait for the revocation beyond a short bound if that is simple and keeps appleAccessRevoked truthful. (2) api/src/routes/auth.ts isTokenUsed (about lines 162-170) lets the sign-in go on when its read fails; after an account deletion a replayed identity token then leaves a new user and account row for that Apple sub (the answer is still 401 token_used, no session). When the insert of the mark after Better Auth's 200 refuses the token as used, remove the user and account that this very request created (and only those: never an account that existed before the request), keeping task 13's invariant (never a user row without its account row). Test: delete the account, break only that read, replay the token, counts stay 0. (3) account.ts: when the batch failed the 503 says 'Nothing was deleted', which is wrong if the batch committed and only its answer was lost; reword so it is true in both cases. Do NOT write openapi/openapi.json; list any spec text change.

## Acceptance criteria

- [x] Tests for items 1 and 2 that fail without the fix
- [x] npm test and npx tsc --noEmit pass

## Relevant files

- api/src/lib/apple-revoke.ts
- api/src/routes/auth.ts
- api/src/routes/account.ts
- api/test

## What's been tried


## Log

- 2026-11-27T19:23:31Z [lead] created (todo)
- 2026-11-27T19:23:45Z [implementer-4] status: todo → in-progress — claimed by implementer-4
- 2026-11-27T19:39:12Z [implementer-4] Item 1 (apple-revoke.ts): readCapped now takes the deadline's signal, cancels the reader on abort (google.ts pattern), checks signal.aborted after every read (a cancelled read can resolve done) and throws DeadlinePassed, so the catch logs 'apple timed out'. Apple's 200 to /auth/revoke counts as revoked without reading its body (it is empty), so a stalled body after the 200 cannot report false for a revocation that happened. Did not shorten the 200's wait below the 8 s deadline: answering earlier would make appleAccessRevoked false for revocations that then succeed; stopChannels is already bounded by withGoogleDeadline. Tests: endless body at the token step, at a refused revoke, and after a revoke 200; each fails (no answer in 3 s) on the old file.
- 2026-11-27T19:39:12Z [implementer-4] Item 2 (routes/auth.ts, src/auth.ts): createAuth(env, creations) fills AuthCreations from databaseHooks user.create.after and account.create.after of the request's own instance (Better Auth 1.7.28 awaits them before the handler answers: with-hooks.mjs, context/transaction.mjs). On token_used after a 200, removeRefusedSignIn acts only when creations.userId === creations.accountUserId === the answer's user.id, then one batch: delete own session; DELETE FROM user WHERE id AND no session left AND no row in entitlements/ai_searches/sync_* (account cascades in the same statement). Rejected: pre-reading the sub's account (stale under a concurrent first sign-in) and creation times. Not on 'failed' (500): the token is unused and the retry needs that account. A failed batch removes only the session (whole stub account left, as before). Tests fail without each guard: no fix (counts not 0), no session guard (same-token and other-token concurrent winners lose their account), no creations check (a pre-existing signed-out account deleted). Residual: a session created and signed out again inside the gap with no data would not stop the delete.
- 2026-11-27T19:39:12Z [implementer-4] Item 3 (account.ts): 503 deletion_unavailable message now 'We could not confirm that your account was deleted. Try again; if you are then asked to sign in, it was deleted'; log line 'database failed; deletion not confirmed'; header comment. Spec text change (openapi.json NOT written): the DELETE /v1/account 503 response description now reads 'auth_unavailable: accounts are not set up on this server, or the session could not be checked; try again. deletion_unavailable: a storage error, so the deletion is not confirmed: usually nothing was deleted, but the deletion may have gone through with only its answer lost. Try again with the same session; a 401 then means the account is gone'. New test: a batch that commits then throws gives the 503 and the retry 401. Also updated memory/architecture.md (task 226 and 223 parts).
- 2026-11-27T19:46:24Z [implementer-4] Second commit: item 1 tests made robust under load (20 s answer bound, 30 s test timeout, 500 ms deadline for the refused-revoke case, default deadline for the revoke-200 case; all three still fail on the pre-fix file, rechecked against 616d252~1). Added a test that D1 enforces session.user_id's foreign key (backs the claim that a sign-in whose session insert comes after the cleanup fails once). Final: npm test 29 files / 2421 tests passed; npx tsc --noEmit clean. Follow-up for the lead: regenerate openapi.json for the new 503 description (task 230 or its own task).
- 2026-11-27T19:46:24Z [implementer-4] status: in-progress → review
- 2026-11-27T19:58:38Z [implementer-4] criterion 1 met: Tests for items 1 and 2 that fail without the fix
- 2026-11-27T19:58:38Z [implementer-4] criterion 2 met: npm test and npx tsc --noEmit pass
- 2026-11-27T19:58:38Z [implementer-4] review: PASS (both criteria verified by the reviewer from a clean git archive of HEAD fd3f412 with npm ci: npm test 'Test Files 29 passed (29) / Tests 2421 passed (2421)', tsc exit 0). Criterion 1: with the four src files put back to 616d252~1, the item 1 tests (3 endless-body cases) and item 2 tests (replay leaves nothing; failed removal) fail; mutations also checked: no session guard fails 2 tests, no creations check fails 1, no data-table guard fails NONE (test gap). Ran throwaways (deleted): legit first sign-in held before its session insert while the replay cleans up gets 500 with an empty body and no bearer, nothing left, and its retry with the same token is 200 with one whole user/account/session; a data row in each of the 8 data tables in the gap keeps user and account; revoke answers 201/204/302/307 give appleAccessRevoked false. Findings for follow-up, none blocking: (a) low: that FK-failed sign-in reaches better-call's console.error('# SERVER_ERROR', error) (node_modules/better-call/dist/router.mjs:94), printing Drizzle's params: the bare (never stored) session token, the deleted user's ID and the User-Agent; pre-existing (a plain sign-in whose session insert fails on HEAD prints the same) but 234 routes real people into it by design; fix with onAPIError.throw and a fixed 500 in toBetterAuth. (b) low: no test pins the data-table guard (routes/auth.ts:282-285). (c) low, ran: two concurrent replays of one used token with the read failing, the non-creator holding its session through the creator's cleanup, leave a whole stub user+account (no session, no data), as before 234. Item 3 wording accurate (caveat: phone's 401 handling not built yet; after a committed-but-lost batch, Apple revocation and Google channel stop never run).
- 2026-11-27T19:59:16Z [lead] status: review → done
