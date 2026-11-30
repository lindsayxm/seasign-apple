---
id: 243
title: API: any AI search attempt uses up the account's day (no give-back)
status: in-progress
owner: implementer-2
depends_on: []
created: 2026-11-30T22:42:44Z
updated: 2026-11-30T22:42:48Z
---

## Goal

The user decided on 2026-11-30 (memory/decisions/2026-11-30-user-decisions.md): any attempt at POST /v1/discover that reaches the point of calling Anthropic uses up the account's one search for the UTC day, whatever Anthropic answers. Remove the give-back built in task 224 (a failed search gave the day back at most twice): one account causes at most 1 call to Anthropic per UTC day. A request refused BEFORE Anthropic would be called (no session, no active 5.99 entitlement, Apple unreachable for the re-check, daily limit) still uses nothing. Read the task 224 entry in memory/architecture.md. Keep the HARD RULE: no AI on a lapsed subscription, tested. Leave give-back columns in place if removing them needs a migration that is not additive; say what you did. If the response texts or status codes the phone sees change, list them in the report (the phone's wording is task-separate). Do NOT write openapi/openapi.json.

## Acceptance criteria

- [ ] Tests: a failed Anthropic call uses up the day; a second request the same UTC day is refused without calling Anthropic; at most 1 Anthropic call per account per UTC day under concurrent requests; refusals before the call use nothing; lapsed or 2.99 accounts never reach Anthropic
- [ ] npm test and npx tsc --noEmit pass

## Relevant files

- api/src/lib/ai-searches.ts
- api/src/routes/discover.ts
- api/src/lib/ai-gate.ts

## What's been tried


## Log

- 2026-11-30T22:42:44Z [li] created (todo)
- 2026-11-30T22:42:48Z [implementer-2] status: todo → in-progress — claimed by implementer-2
