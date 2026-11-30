---
id: 232
title: API accounts: what to do with Apple's consent-revoked notices (Sign in with Apple server-to-server notifications)
status: in-progress
owner: implementer-1
depends_on: []
created: 2026-11-27T17:06:50Z
updated: 2026-11-30T22:42:48Z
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
- 2026-11-30T22:42:44Z [li] LEAD 2026-11-30: the user decided (memory/decisions/2026-11-30-user-decisions.md): a consent-revoked or account-deleted notice from Apple ends that person's sessions; data and subscription stay. Build the endpoint for Apple's Sign in with Apple server-to-server notifications: verify Apple's signed JWT (issuer, audience = the bundle ID, signature against Apple's public keys; look the format up in sosumi, do not rely on memory), find the account by the Apple subject, delete its sessions. Never trust an unverified body; fixed answers that do not reveal which accounts exist. Do NOT write openapi/openapi.json (another API task runs alongside; the spec is regenerated in a later task); if the route is registered in the OpenAPI app, say so in your report.
- 2026-11-30T22:42:44Z [li] status: backlog → todo
- 2026-11-30T22:42:48Z [implementer-1] status: todo → in-progress — claimed by implementer-1
