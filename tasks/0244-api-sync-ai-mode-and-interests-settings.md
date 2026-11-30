---
id: 244
title: API: sync AI mode and interests (settings keys)
status: in-progress
owner: implementer-3
depends_on: []
created: 2026-11-30T22:42:44Z
updated: 2026-11-30T22:42:48Z
---

## Goal

The user decided on 2026-11-30 (memory/decisions/2026-11-30-user-decisions.md) that AI mode and interests sync between phones. Read the task 222 and 233 entries in memory/architecture.md and api/src/routes/sync.ts, api/src/lib/sync-store.ts. Add the settings keys the phone needs for its AI mode (list only / AI) and its interests to /v1/sync/settings with validation (caps, the hidden-character rule), last writer wins like the other keys. Look at how the phone stores them (ios/Seasign/AISearch/, Settings model) so the keys and caps match what the phone can hold. Interests are personal text: encrypt them at rest with the existing sync encryption (as calendar links are) unless that is impractical, and say which you did; never log them. Syncing a mode of AI must not let anything run AI: POST /v1/discover keeps its own checks (HARD RULE: no AI on a lapsed subscription; a test that a lapsed or 2.99 account with synced mode AI still gets no search). Do NOT write openapi/openapi.json; a phone task regenerates it.

## Acceptance criteria

- [ ] Tests: both keys round-trip between two phones, validation and caps, account deletion removes them, interests not readable in the stored row if encrypted, the hard-rule test
- [ ] npm test and npx tsc --noEmit pass

## Relevant files

- api/src/routes/sync.ts
- api/src/lib/sync-store.ts

## What's been tried


## Log

- 2026-11-30T22:42:44Z [li] created (todo)
- 2026-11-30T22:42:48Z [implementer-3] status: todo → in-progress — claimed by implementer-3
