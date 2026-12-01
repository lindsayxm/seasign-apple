---
id: 255
title: API: POST /v1/discover on the person's own key (Anthropic or OpenAI); no server AI key
status: todo
owner: 
depends_on: []
created: 2026-12-01T14:28:30Z
updated: 2026-12-01T14:28:30Z
---

## Goal

Follow plans/2026-12-01-free-app-own-ai-key.md, API item 1, and the hard rule in AGENTS.md (Seasign never pays for AI). POST /v1/discover goes back to the person's own key: header X-LLM-Key, body provider 'anthropic' or 'openai', interests, timezone; no session, no D1, no KV; rate limit per IP like the other open /v1 routes. Restore by reading the old files with 'git show eb9125d^:<path>' (api/src/routes/discover.ts, api/src/llm/*, api/test/discover*) and re-applying by hand on top of today's code; do not revert commits. Gemini and Perplexity stay removed. Remove the AI gate, the daily reservation and the kept result (api/src/lib/ai-gate.ts, ai-searches.ts, ai-use-marks.ts and their use) and ANTHROPIC_API_KEY from api/src/env.d.ts, the test environment and the example environment file. Database tables and migrations stay untouched (keep the table definitions in schema.ts so drizzle-kit generates no drop). DELETE /v1/account keeps deleting ai_searches rows. Check each provider's current model name and web-search tool against its documentation (Anthropic: keep Claude Haiku 5.5 with the web search tool as today; OpenAI: read the current docs, do not trust the old commit). Plain fetch, no SDK. Do NOT regenerate openapi/openapi.json: the phone task 258 does that (the phone lane is building against the current spec meanwhile). Deleting the files named here is approved by the user.

## Acceptance criteria

- [ ] A request with no X-LLM-Key, or one of the wrong shape, is refused 400 and a test proves no outbound fetch was made
- [ ] A test fails if any file under api/src names ANTHROPIC_API_KEY or reads another server-side AI key; the key in X-LLM-Key appears in no log line, error body, KV or D1 write (tests)
- [ ] provider accepts only anthropic and openai; each adapter calls one fixed host; provider errors map to fixed codes with fixed text
- [ ] In api/: npm test passes and npx tsc --noEmit exits 0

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
