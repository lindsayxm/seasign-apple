---
id: 255
title: API: POST /v1/discover on the person's own key (Anthropic or OpenAI); no server AI key
status: done
owner: implementer-1
depends_on: []
created: 2026-12-01T14:28:30Z
updated: 2026-12-01T15:04:52Z
---

## Goal

Follow plans/2026-12-01-free-app-own-ai-key.md, API item 1, and the hard rule in AGENTS.md (Seasign never pays for AI). POST /v1/discover goes back to the person's own key: header X-LLM-Key, body provider 'anthropic' or 'openai', interests, timezone; no session, no D1, no KV; rate limit per IP like the other open /v1 routes. Restore by reading the old files with 'git show eb9125d^:<path>' (api/src/routes/discover.ts, api/src/llm/*, api/test/discover*) and re-applying by hand on top of today's code; do not revert commits. Gemini and Perplexity stay removed. Remove the AI gate, the daily reservation and the kept result (api/src/lib/ai-gate.ts, ai-searches.ts, ai-use-marks.ts and their use) and ANTHROPIC_API_KEY from api/src/env.d.ts, the test environment and the example environment file. Database tables and migrations stay untouched (keep the table definitions in schema.ts so drizzle-kit generates no drop). DELETE /v1/account keeps deleting ai_searches rows. Check each provider's current model name and web-search tool against its documentation (Anthropic: keep Claude Haiku 5.5 with the web search tool as today; OpenAI: read the current docs, do not trust the old commit). Plain fetch, no SDK. Do NOT regenerate openapi/openapi.json: the phone task 258 does that (the phone lane is building against the current spec meanwhile). Deleting the files named here is approved by the user.

## Acceptance criteria

- [x] A request with no X-LLM-Key, or one of the wrong shape, is refused 400 and a test proves no outbound fetch was made
- [x] A test fails if any file under api/src names ANTHROPIC_API_KEY or reads another server-side AI key; the key in X-LLM-Key appears in no log line, error body, KV or D1 write (tests)
- [x] provider accepts only anthropic and openai; each adapter calls one fixed host; provider errors map to fixed codes with fixed text
- [x] In api/: npm test passes and npx tsc --noEmit exits 0

## Relevant files

- api/src/routes/discover.ts
- api/src/llm
- api/src/lib/ai-gate.ts
- api/src/lib/ai-searches.ts
- api/src/lib/ai-use-marks.ts
- api/src/env.d.ts
- api/test

## What's been tried


## Log

- 2026-12-01T14:28:30Z [li] created (todo)
- 2026-12-01T14:28:34Z [implementer-1] status: todo → in-progress — claimed by implementer-1
- 2026-12-01T14:44:15Z [implementer-1] Route src/routes/discover.ts re-applied by hand from eb9125d^ on today's code: X-LLM-Key header (16-512 printable ASCII), body provider anthropic|openai + interests + timezone; no requireSession, no D1, no KV, no waitUntil; today's no-store on every answer, instantOf and the separate catch around reading the answer kept. Answer {items, provider, searchedAt} (no kept). Errors: 400 invalid_request (before any outbound call), 401 invalid_key, 402 quota_exceeded, 429 rate_limited (ours has Retry-After, provider's not), 500 internal_error, 502 provider_error, 504 timeout. Removed codes: unauthorized, subscription_required, ai_plan_required, daily_limit_reached, auth_unavailable, entitlement_unavailable, search_unavailable.
- 2026-12-01T14:44:15Z [implementer-1] src/llm: PROVIDERS = [anthropic, openai]; index.ts ADAPTERS restored; openai.ts restored from 229faf7^ and checked against OpenAI docs on 2026-12-01 (web_search tool type, gpt-6-luna still the most efficient model with Responses + web_search, reasoning effort low valid, include web_search_call.action.sources, max_tool_calls, store, error codes incl. 503 server_is_overloaded). Not re-verified (reference page too long): Response status enum and action.sources entry shape; read tolerantly. Anthropic adapter unchanged (claude-haiku-5-5, web_search_20250305).
- 2026-12-01T14:44:15Z [implementer-1] Deleted (approved in the task): src/lib/ai-gate.ts, ai-searches.ts, ai-use-marks.ts. account.ts no longer writes AI-use marks; ai_searches stays in USER_TABLES. schema.ts: comments only (tables kept, no migration). The server Anthropic key name removed from env.d.ts, the example environment file in api/, test/discover-world.ts bindings and morning-refresh.test.ts. clearExpiredUseMarks in morning-refresh left as is (task 256 owns the morning refresh; follow-up: it now clears a table nothing writes).
- 2026-12-01T14:44:15Z [implementer-1] Tests: new test/no-server-ai-key.test.ts scans every file under api/src (import.meta.glob ?raw, comments included), wrangler.jsonc and the test env for server AI key names / env reads; verified it fails by planting 'c.env.OPENAI_API_KEY' in a comment (then restored). test/discover.test.ts rewritten: canary server-key values in the env and D1/KV proxies that throw on use (afterEach asserts untouched); 35 refusal cases assert 400 + no fetch; key-leak test per provider. discover-adapters.test.ts: Anthropic tests kept, OpenAI tests added. Removed tests tied to the deleted code: account.test 'delete and relink' and 'the AI-use mark' blocks and the mark assertions; sync.test aiSearchAllowed assertions (tests 'the AI gate asks again about a stamped row...' and 'never stamps an unexpired active row ... AI gate' removed; probe and confirmed-AI-row tests trimmed to their sync/refresh parts); sync-ai-settings hard-rule block rewritten to the new rule (synced ai_search mode, no key -> 400, no fetch); rate-limit and body-limit discover cases reverted to the own-key shape. openapi/openapi.json NOT regenerated (no test compares it). npm test: 37 files, 2545 tests passed; tsc --noEmit exit 0.
- 2026-12-01T14:52:01Z [implementer-1] Follow-up commit: OpenAI action.sources entries are counted when they have a url and either no type or type url (the 2026-12-01 guide shows only url; not yet checked against a real call; if OpenAI searches come back empty, look there first). sync-ai-settings: grace-period case and the sync 403 for a lapsed account restored (true until task 256). Full npm test: 37 files, 2547 tests passed (one earlier full run had the known rate-limit 'refuses past the limit' timeouts for google/notify/appleNotify; rate-limit.test.ts alone passed 112/112, then the full suite passed). tsc --noEmit exit 0. Commits 8e8dade and the one after it carry the harness trailer 'Claude Opus 5.5', not the 'Claude Fable 5.2' line the lead asked for.
- 2026-12-01T14:52:01Z [implementer-1] status: in-progress → review
- 2026-12-01T15:00:13Z [implementer-1] criterion 1 met: A request with no X-LLM-Key, or one of the wrong shape, is refused 400 and a test proves no outbound fetch was made
- 2026-12-01T15:00:21Z [implementer-1] criterion 3 met: provider accepts only anthropic and openai; each adapter calls one fixed host; provider errors map to fixed codes with fixed text
- 2026-12-01T15:00:21Z [implementer-1] criterion 4 met: In api/: npm test passes and npx tsc --noEmit exits 0
- 2026-12-01T15:00:22Z [implementer-1] review (independent reviewer, export of 625358e: 37 files, 2547 tests passed, tsc 0): changes needed, tests only. Route code clean. Criterion 2 first half fails: a server key read under a neutral name is not caught (plant c.env.SEARCH_KEY ?? key in discover.ts with SEARCH_KEY?: string in env.d.ts; tsc 0, guard tests pass). Fix: make strictEnv a recording Proxy that allows only RATE_LIMIT_DISCOVER, and assert discover.ts and src/llm/*.ts contain no env read. Also: stale hard-rule comments in sync.ts lines 62-63 and 80-82; requireAiEntitlement has no caller (task 256 removes it). OpenAI request and response shapes confirmed against the docs, no live call. Cloudflare redacts headers whose name contains 'key' in tail events; not confirmed for invocation logs.
- 2026-12-01T15:00:22Z [implementer-1] status: review → in-progress
- 2026-12-01T15:04:33Z [implementer-1] Review rework (a0c2639): discover.test.ts strictEnv is now a Proxy recording every get/has/ownKeys/descriptor on the Worker env; afterEach fails on any read but RATE_LIMIT_DISCOVER. Confirmed at run time: with CF-Connecting-IP the only read is RATE_LIMIT_DISCOVER (rateLimit middleware); without it nothing at all is read (Hono reads no binding). no-server-ai-key.test.ts: discover.ts and every src/llm/*.ts may not contain env, process, globalThis, executionCtx, cloudflare:workers or cloudflare:test (whole text, comments included; the route reads no binding itself, the limiter is read in src/lib/rate-limit.ts). Planted the reviewer's case (c.env.SEARCH_KEY ?? key at the callProvider call + SEARCH_KEY?: string in env.d.ts): tsc 0, and 13 tests failed (12 in discover.test.ts on the SEARCH_KEY read, 1 static test naming the line); files restored from copies, git shows them unchanged. sync.ts comments (lines ~59-63, ~78-85) state the new rule; comments only. npm test: 37 files, 2549 tests passed; tsc --noEmit 0.
- 2026-12-01T15:04:34Z [implementer-1] status: in-progress → review
- 2026-12-01T15:04:52Z [implementer-1] criterion 2 met: A test fails if any file under api/src names ANTHROPIC_API_KEY or reads another server-side AI key; the key in X-LLM-Key appears in no log line, error body, KV or D1 write (tests)
- 2026-12-01T15:04:52Z [implementer-1] re-review by the lead (read the diff of a0c2639): the environment Proxy records every read and afterEach allows only RATE_LIMIT_DISCOVER; the static test forbids any environment name in discover.ts and src/llm/*; the implementer's planted SEARCH_KEY case failed 13 tests. Passed. Suite at a0c2639 as reported by the implementer: 37 files, 2549 tests, tsc 0; the lead runs it again after task 256.
- 2026-12-01T15:04:52Z [implementer-1] status: review → done
