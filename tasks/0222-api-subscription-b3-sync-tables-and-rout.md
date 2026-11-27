---
id: 222
title: API subscription B3: sync tables and routes (settings, calendar links, sites, saved items, list items)
status: in-progress
owner: implementer-3
depends_on: [13, 227]
created: 2026-11-25T02:31:50Z
updated: 2026-11-27T18:16:27Z
---

## Goal

Read plans/2026-11-24-account-and-subscription.md (phase B), memory/decisions/2026-11-24-subscription-gate-and-ai-lapse-rule.md and memory/notes/2026-11-24-storekit-research.md first. The sync tables and routes from the v1 plan, each query scoped by the session's user ID and refused without an active entitlement (the B2 check). Decide and record the merge rule (per-row updated-at, deletions as tombstones) and stable IDs for the starter sites and list items so two devices do not duplicate them (see the note on task 220). Calendar links are credentials: say how they are stored. Spec and Swift client regenerated; the iOS app still builds.

## Acceptance criteria

- [ ] Tests: one user never reads or writes another's rows; refused without a session and without an active entitlement; merge and deletion rules
- [ ] npm test and npx tsc --noEmit pass; spec and client regenerated; iOS builds

## Relevant files

- api/src/db/schema.ts
- api/src/routes
- api/test
- openapi

## What's been tried


## Log

- 2026-11-25T02:31:50Z [li] created (backlog)
- 2026-11-27T16:41:19Z [lead] depends on: #13, #221 → #13, #227
- 2026-11-27T17:37:53Z [lead] Lead: paid sync routes mount requireSession and requireEntitlement (either tier). Before refusing a row that looks expired, call refreshFromApple (task 228) with the per-account limiter, so a lost renewal notification does not lock out a payer. On lapse sync pauses (the user, 2026-11-24). Seeded starter rows have random IDs and will duplicate across devices: give synced rows stable IDs or a de-duplication rule (from task 218's review).
- 2026-11-27T18:15:38Z [lead] status: backlog → todo
- 2026-11-27T18:15:38Z [implementer-3] status: todo → in-progress — claimed by implementer-3
- 2026-11-27T18:16:27Z [lead] Lead: (1) do NOT write openapi/openapi.json or regenerate the Swift client (same reason as task 224: the iOS lane builds from that file; task 230 regenerates). List in your notes how the spec will change. The criterion's 'spec and client regenerated; iOS builds' is replaced by that list. (2) Calendar links are credentials: store them encrypted at rest (AES-GCM through WebCrypto, key from a Worker secret the user sets, named in env.d.ts with a placeholder in the example environment file; missing secret answers 503 on the routes that need it), never logged, never in an error answer. (3) Sync routes take requireSession and requireEntitlement (either tier). The AI tier is not needed for sync. (4) Rows are deleted with the account (task 223 follows).
