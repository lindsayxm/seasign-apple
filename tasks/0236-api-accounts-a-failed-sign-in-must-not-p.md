---
id: 236
title: API accounts: a failed sign-in must not print the session token (Better Auth's own error logger)
status: done
owner: implementer-4
depends_on: []
created: 2026-11-27T19:59:16Z
updated: 2026-11-27T20:15:25Z
---

## Goal

From task 234's review (passed). (1) A sign-in whose session insert fails (now reachable by ordinary people when a replay's cleanup deletes the user first) goes through console.error('# SERVER_ERROR: ', error) in node_modules/better-call/dist/router.mjs:94, skipping the message-only logger in api/src/auth.ts, and prints Drizzle's query parameters: the bare session token, the user ID and the User-Agent; the answer is a 500 with an empty body. Stop that: for example onAPIError: { throw: true } with the error caught in toBetterAuth (api/src/routes/auth.ts:79-92), a fixed log line, and the fixed AUTH_SIGN_IN_FAILED answer; look the option up in the better-auth MCP server for the installed version. Check every allow-listed /api/auth route (sign-in, get-session, sign-out) with D1 failing at each statement: no token, user ID or User-Agent in any console output. (2) Add a test that fails when the data-table guard of the token_used cleanup (routes/auth.ts:282-285) is removed. (3) Correct the 'nothing printed' wording in memory/architecture.md if it is still not true after the fix.

## Acceptance criteria

- [x] Tests with console captured: no session token, user ID or User-Agent printed on any failing path; the 500 has the fixed body
- [x] npm test and npx tsc --noEmit pass

## Relevant files

- api/src/auth.ts
- api/src/routes/auth.ts
- api/test/auth.test.ts

## What's been tried


## Log

- 2026-11-27T19:59:16Z [lead] created (todo)
- 2026-11-27T19:59:16Z [implementer-4] status: todo → in-progress — claimed by implementer-4
- 2026-11-27T20:11:19Z [implementer-4] Fix: onAPIError: { throw: true } in src/auth.ts (installed types: @better-auth/core init-options.d.mts; used only by the router's onError in better-auth api/index.mjs), so a non-APIError (a D1 error) is thrown out of auth.handler instead of better-call's console.error('# SERVER_ERROR: ', error) (router.mjs:94, the only print in better-call; one installed copy) and Better Auth's default error logging. toBetterAuth catches the throw, and also maps any Better Auth answer >= 500 or 3xx, to a fixed line 'auth: <step> failed inside Better Auth' and fixed answers: sign-in 500 AUTH_SIGN_IN_FAILED (token stays unused, marked only after a 200), get-session 503 SESSION_UNAVAILABLE (was Better Auth's 500; same as requireSession; the task 226 test now expects 503), sign-out 500 AUTH_SIGN_OUT_FAILED (defensive: Better Auth answers a failed sign-out {success:true}, so no D1 path reaches it, untested). The 3xx: a D1 error on the user lookup made Better Auth redirect (302) to its error page, which the allow-list serves as 404. APIErrors (401s) are answered as before; token_used, single use and the cleanup unchanged. Still printed: '[auth] INTERNAL_SERVER_ERROR' (message-only logger). Not reachable: transaction.mjs logs a failing after-commit hook with the core logger (prints its args); our create.after hooks only assign.
- 2026-11-27T20:11:19Z [implementer-4] Tests (auth.test.ts): dbFailingAtStep fails the n-th SQL call (run/all/first/raw or a batch) at run time and records every bound string; for first sign-in (9 steps), returning sign-in, get-session and sign-out, each step is failed in turn and no bound value of 12+ characters, token, bearer, user ID or User-Agent may appear in any console output; every 500 has the fixed body and the same token's retry is 200. Plus: session-insert failure test; a real FK failure on the session insert (user deleted after Better Auth's last read); the data-guard test (user made by the replay, a sync_state row written in the gap, no session: kept). Mutations: without onAPIError.throw 3 tests fail (tokens printed); without the status mapping 3 fail; without the data guard the data test fails. memory/architecture.md NOT edited: another implementer has an uncommitted Sync hunk in it (line 194). Proposed wording for line 192, replacing '(tests check no email, ID token, session token or secret is printed)': '(tests check no email, ID token, session token or secret is printed; since task 236 also on failures inside Better Auth: onAPIError.throw sends a D1 error out of auth.handler instead of better-call printing it with its query parameters, and src/routes/auth.ts answers fixed bodies: sign-in 500 internal_error with the token still usable, get-session 503 auth_unavailable SESSION_UNAVAILABLE (was 500), sign-out 500 (unreachable: Better Auth answers a failed sign-out as success); a 3xx from Better Auth (a D1 error on the user lookup redirected to its error page) is the same fixed failure)'. Final: npm test 29 files / 2437 tests passed; tsc clean. No spec change (these routes are not in openapi.json).
- 2026-11-27T20:11:19Z [implementer-4] status: in-progress → review
- 2026-11-27T20:15:01Z [implementer-4] criterion 1 met: Tests with console captured: no session token, user ID or User-Agent printed on any failing path; the 500 has the fixed body
- 2026-11-27T20:15:01Z [implementer-4] criterion 2 met: npm test and npx tsc --noEmit pass
- 2026-11-27T20:15:01Z [implementer-4] review: PASS (both criteria verified by the reviewer from a clean git archive of HEAD ca6f2ac with npm ci: npm test 'Test Files 29 passed (29) / Tests 2437 passed (2437)', npx tsc --noEmit exit 0). Reran the task 234 F1 probe (a legitimate first sign-in held before its session insert while a refused replay deletes the user): now 500 with the fixed AUTH_SIGN_IN_FAILED body, no bearer, log only 'auth: sign-in failed inside Better Auth', no '# SERVER_ERROR', no user ID, User-Agent, sub, email or token; the retry with the same token is 200. Independent probe failing the n-th prepare() synchronously (a different shape from dbFailingAtStep): first sign-in 10 steps (200 at the three fail-open steps, 500 fixed body with retry 200, or 401 OAUTH_LINK_ERROR from Better Auth when the user/account insert fails), get-session 503 SESSION_UNAVAILABLE at both steps, sign-out 200 {success:true} at all 5; nothing printed and no bound value in any 4xx/5xx body. Mutations: without onAPIError.throw 3 of the task's tests and both probes fail (the F1 probe prints the user ID and User-Agent again); without the status mapping 2 fail; without the data-table guard the new data test fails. Read node_modules: with throw, Better Auth's onError rethrows and better-call's inner catch still answers APIErrors (401s unchanged; FOUND returns early, giving the 302 that is now mapped); router.mjs:94 is the only console print in better-call; agree the transaction.mjs default-logger print is unreachable here (only queued after-commit hooks without onError on a failed run with transaction:false: ours only assign, the email-verification send is not configured). No legitimate 3xx exists on these three JSON calls with an ID token. Follow-ups, not blocking: (a) sign-out answers 200 success when D1 fails at any step, so the session row stays valid server-side (pre-existing, task 226; it is why AUTH_SIGN_OUT_FAILED is unreachable and untested); (b) memory/architecture.md not updated (the implementer's proposed wording is in the log; the get-session 500 to 503 change should be recorded once the other hunk is committed).
- 2026-11-27T20:15:25Z [lead] status: review → done
