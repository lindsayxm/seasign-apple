---
id: 236
title: API accounts: a failed sign-in must not print the session token (Better Auth's own error logger)
status: in-progress
owner: implementer-4
depends_on: []
created: 2026-11-27T19:59:16Z
updated: 2026-11-27T19:59:16Z
---

## Goal

From task 234's review (passed). (1) A sign-in whose session insert fails (now reachable by ordinary people when a replay's cleanup deletes the user first) goes through console.error('# SERVER_ERROR: ', error) in node_modules/better-call/dist/router.mjs:94, skipping the message-only logger in api/src/auth.ts, and prints Drizzle's query parameters: the bare session token, the user ID and the User-Agent; the answer is a 500 with an empty body. Stop that: for example onAPIError: { throw: true } with the error caught in toBetterAuth (api/src/routes/auth.ts:79-92), a fixed log line, and the fixed AUTH_SIGN_IN_FAILED answer; look the option up in the better-auth MCP server for the installed version. Check every allow-listed /api/auth route (sign-in, get-session, sign-out) with D1 failing at each statement: no token, user ID or User-Agent in any console output. (2) Add a test that fails when the data-table guard of the token_used cleanup (routes/auth.ts:282-285) is removed. (3) Correct the 'nothing printed' wording in memory/architecture.md if it is still not true after the fix.

## Acceptance criteria

- [ ] Tests with console captured: no session token, user ID or User-Agent printed on any failing path; the 500 has the fixed body
- [ ] npm test and npx tsc --noEmit pass

## Relevant files

- api/src/auth.ts
- api/src/routes/auth.ts
- api/test/auth.test.ts

## What's been tried


## Log

- 2026-11-27T19:59:16Z [lead] created (todo)
- 2026-11-27T19:59:16Z [implementer-4] status: todo → in-progress — claimed by implementer-4
