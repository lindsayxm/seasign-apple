---
id: 225
title: API subscription B6: Cron morning refresh for subscribed accounts only
status: in-progress
owner: implementer-1
depends_on: []
created: 2026-11-25T02:31:50Z
updated: 2026-11-27T19:08:19Z
---

## Goal

Read plans/2026-11-24-account-and-subscription.md (phase B), memory/decisions/2026-11-24-subscription-gate-and-ai-lapse-rule.md and memory/notes/2026-11-24-storekit-research.md first. The Cron Trigger morning refresh from the v1 plan, run only for accounts with an active entitlement; list refresh only unless the entitlement is active at that moment for AI (hard rule).

## Acceptance criteria

- [ ] Tests: an account without an active entitlement is skipped and costs no fetch
- [ ] npm test and npx tsc --noEmit pass

## Relevant files

- api/src
- api/wrangler.jsonc
- api/test

## What's been tried


## Log

- 2026-11-25T02:31:50Z [li] created (backlog)
- 2026-11-27T16:41:20Z [lead] Lead, 2026-11-27, the user's decision: the morning refresh fetches followed sites only and NEVER runs AI.
- 2026-11-27T19:08:19Z [lead] status: backlog → todo
- 2026-11-27T19:08:19Z [lead] depends on: #222 → none
- 2026-11-27T19:08:19Z [implementer-1] status: todo → in-progress — claimed by implementer-1
