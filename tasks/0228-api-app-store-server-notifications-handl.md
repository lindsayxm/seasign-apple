---
id: 228
title: API: App Store Server Notifications handler and the re-check with Apple
status: todo
owner: 
depends_on: [227]
created: 2026-11-27T16:40:41Z
updated: 2026-11-27T16:41:19Z
---

## Goal

Read plans/2026-11-27-two-tiers-and-own-ai-key.md, memory/decisions/2026-11-27-user-decisions.md and memory/decisions/2026-11-24-subscription-gate-and-ai-lapse-rule.md (the HARD RULE) first. An open endpoint POST /v1/apple/notifications for App Store Server Notifications V2. The notification's content is never trusted: decode the payload only to read the original transaction ID; if that ID is already in entitlements, ask Apple for the current status (the client of the previous task) and record the answer; an unknown ID is answered 200 and dropped, and Apple is NOT called for it. Body cap, rate limit, fixed answers; a D1 or Apple failure answers 5xx so Apple retries. Also a function refreshFromApple(db, userId) that re-asks Apple for the account's rows, for use by discover when a record was last confirmed more than an hour ago, and for an expired row before a paid route refuses (a lost renewal notification must not lock out a payer, and a lost refund must not extend access).

## Acceptance criteria

- [ ] Tests: renewal, expiry, refund, upgrade notifications each end in Apple's answer being recorded; forged content changes nothing; unknown ID makes no call to Apple; oversize body refused; Apple failure answers 5xx and writes nothing
- [ ] npm test and npx tsc --noEmit pass; spec and Swift client regenerated if the spec changed

## Relevant files

- api/src/lib/entitlements.ts
- api/src/lib/appstore.ts
- api/src/routes/apple-notifications.ts
- api/test

## What's been tried


## Log

- 2026-11-27T16:40:41Z [lead] created (todo)
- 2026-11-27T16:41:19Z [lead] depends on: none → #227
