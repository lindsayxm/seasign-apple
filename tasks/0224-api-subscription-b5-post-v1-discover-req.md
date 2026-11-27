---
id: 224
title: API subscription B5: POST /v1/discover requires an active entitlement (hard rule)
status: backlog
owner: 
depends_on: [228]
created: 2026-11-25T02:31:50Z
updated: 2026-11-27T16:41:19Z
---

## Goal

Read plans/2026-11-27-two-tiers-and-own-ai-key.md, memory/decisions/2026-11-27-user-decisions.md and memory/decisions/2026-11-24-subscription-gate-and-ai-lapse-rule.md (the HARD RULE) first. POST /v1/discover runs on Seasign's own Claude key and only for a signed-in account whose entitlement is active and is the ai product. (1) Mount requireSession and the active-AND-ai-tier gate; before the gate answers, when the account's record was last confirmed with Apple more than an hour ago, re-ask Apple (refreshFromApple of task 228); Apple unreachable is 503 and nothing is sent to Anthropic. (2) The key is the Worker secret ANTHROPIC_API_KEY (named in env.d.ts, a placeholder in the example environment file, never read by you, never logged); missing is 503. Remove the X-LLM-Key header and the provider field from the request; delete the OpenAI, Gemini and Perplexity adapters and their tests (the user approved); the model stays Claude Haiku 5.5. (3) One search per account per UTC day: a D1 table (new migration), the reservation made in one atomic statement BEFORE Anthropic is called so two requests at once cannot both pass; the reservation is given back only when Anthropic returned no billable answer (network failure or error status). The day's result is kept for the account (D1 or KV, keyed by the session user ID, never by client input); a later request the same day answers the kept result marked as kept and makes no call; with nothing kept it answers a fixed daily-limit error. (4) Regenerate the spec and the Swift client; the iOS app will not compile against the new client until task 230, so say in your notes exactly what breaks and leave the iOS sources alone.

## Acceptance criteria

Tests: no session 401; base tier, expired, billing retry, grace, revoked, no row each 403 with NO call to Anthropic (the stub records calls); stale record re-asks Apple; Apple unreachable 503 and no call; missing ANTHROPIC_API_KEY 503
Tests: two requests at once make one call to Anthropic; second request the same day returns the kept result with no call; an Anthropic failure gives the reservation back; the key never appears in a log line or an answer
npm test and npx tsc --noEmit pass; npm run openapi run and the Swift client regenerated

## Relevant files

- api/src/routes/discover.ts
- api/test

## What's been tried


## Log

- 2026-11-25T02:31:50Z [li] created (backlog)
- 2026-11-27T16:41:19Z [lead] edited section: Goal
- 2026-11-27T16:41:19Z [lead] edited section: Acceptance criteria
- 2026-11-27T16:41:19Z [lead] depends on: #221 → #228
