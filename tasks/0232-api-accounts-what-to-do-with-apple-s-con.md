---
id: 232
title: API accounts: what to do with Apple's consent-revoked notices (Sign in with Apple server-to-server notifications)
status: backlog
owner: 
depends_on: []
created: 2026-11-27T17:06:50Z
updated: 2026-11-27T17:06:50Z
---

## Goal

From task 226 item 3. Apple can notify a server when a person stops using Sign in with Apple for the app or deletes their Apple Account. No decision covers it: the user must choose (delete the account and its data, sign the sessions out only, or ignore). Ask the user, record the answer, then build the endpoint if wanted. Revocation at account deletion is task 223 and is separate.

## Acceptance criteria

- [ ] The user's decision is recorded in memory/decisions/
- [ ] If an endpoint is built: tests, npm test and tsc pass

## Relevant files


## What's been tried


## Log

- 2026-11-27T17:06:50Z [lead] created (backlog)
