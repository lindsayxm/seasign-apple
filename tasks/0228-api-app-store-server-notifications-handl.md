---
id: 228
title: API: App Store Server Notifications handler and the re-check with Apple
status: in-progress
owner: implementer-1
depends_on: []
created: 2026-11-27T16:40:41Z
updated: 2026-11-27T17:19:02Z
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
- 2026-11-27T17:05:38Z [lead] Lead, from task 227's report: (1) the hourly re-check needs a 'last confirmed with Apple' time. updated_at moves only when a write lands, so an identical answer never advances it: add a confirmed_at column (new migration) set on every successful answer from Apple for that row, and make refreshFromApple and the link route set it. (2) An upgrade may arrive as a second original transaction ID with the old one marked isUpgraded: when refreshing an account's rows, a row Apple now reports as upgraded or not active must be recorded as such, so an old base row does not stay active. (3) Task 227 is being reviewed while you work in the same files; its findings will be sent to you to apply.
- 2026-11-27T17:05:43Z [lead] depends on: #227 → none
- 2026-11-27T17:05:43Z [implementer-1] status: todo → in-progress — claimed by implementer-1
- 2026-11-27T17:05:43Z [lead] Lead: the dependency on task 227 was removed so this could be claimed while 227 is in review (its code is committed: a54a3e4, 8201c54). The review's findings for 227 will be applied by this task's implementer.
- 2026-11-27T17:15:51Z [lead] Lead, from task 229 (Xcode StoreKit test environment, both runtimes): an upgrade from base to ai keeps the base purchase's original transaction ID, marks the base transaction isUpgraded, and the upgrade's transaction carries its OWN new appAccountToken, not the first purchase's. Real App Store behaviour is still unverified.
- 2026-11-27T17:19:02Z [lead] Lead, from task 227's review (passed; three small additions for this task): (1) appstore.ts readItem: signedAt is the later of the transaction's and the renewal info's signedDate, so a self-contradicting answer (status active, the pre-revocation transaction, later renewal info) overwrote a stored revocation in the reviewer's test. Make it fail closed: an answer whose transaction carries a revocation, or whose parts disagree, must never be recorded as active over a stored revocation. (2) A per-user limit on the link route and on re-checks as well as the per-IP one, so many IPs under free accounts cannot use up the In-App Purchase key's quota at Apple. (3) isUpgraded that is present and not boolean false is treated as upgraded (the string 'true' was linked).
