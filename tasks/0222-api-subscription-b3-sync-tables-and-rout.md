---
id: 222
title: API subscription B3: sync tables and routes (settings, calendar links, sites, saved items, list items)
status: done
owner: implementer-3
depends_on: [13, 227]
created: 2026-11-25T02:31:50Z
updated: 2026-11-27T19:07:49Z
---

## Goal

Read plans/2026-11-24-account-and-subscription.md (phase B), memory/decisions/2026-11-24-subscription-gate-and-ai-lapse-rule.md and memory/notes/2026-11-24-storekit-research.md first. The sync tables and routes from the v1 plan, each query scoped by the session's user ID and refused without an active entitlement (the B2 check). Decide and record the merge rule (per-row updated-at, deletions as tombstones) and stable IDs for the starter sites and list items so two devices do not duplicate them (see the note on task 220). Calendar links are credentials: say how they are stored. Spec and Swift client regenerated; the iOS app still builds.

## Acceptance criteria

- [x] Tests: one user never reads or writes another's rows; refused without a session and without an active entitlement; merge and deletion rules
- [x] npm test and npx tsc --noEmit pass; spec and client regenerated; iOS builds

## Relevant files

- api/src/db/schema.ts
- api/src/routes
- api/test
- openapi

## What's been tried

- First cursor design (plain revision, reset when cursor>0 and below the purge floor) reset a pull from 0 on its own continuation pages whenever live rows were older than a dropped tombstone. Replaced by the cursor '<revision>.<floor>' (reset only when the floor rose since).

## Log

- 2026-11-25T02:31:50Z [li] created (backlog)
- 2026-11-27T16:41:19Z [lead] depends on: #13, #221 → #13, #227
- 2026-11-27T17:37:53Z [lead] Lead: paid sync routes mount requireSession and requireEntitlement (either tier). Before refusing a row that looks expired, call refreshFromApple (task 228) with the per-account limiter, so a lost renewal notification does not lock out a payer. On lapse sync pauses (the user, 2026-11-24). Seeded starter rows have random IDs and will duplicate across devices: give synced rows stable IDs or a de-duplication rule (from task 218's review).
- 2026-11-27T18:15:38Z [lead] status: backlog → todo
- 2026-11-27T18:15:38Z [implementer-3] status: todo → in-progress — claimed by implementer-3
- 2026-11-27T18:16:27Z [lead] Lead: (1) do NOT write openapi/openapi.json or regenerate the Swift client (same reason as task 224: the iOS lane builds from that file; task 230 regenerates). List in your notes how the spec will change. The criterion's 'spec and client regenerated; iOS builds' is replaced by that list. (2) Calendar links are credentials: store them encrypted at rest (AES-GCM through WebCrypto, key from a Worker secret the user sets, named in env.d.ts with a placeholder in the example environment file; missing secret answers 503 on the routes that need it), never logged, never in an error answer. (3) Sync routes take requireSession and requireEntitlement (either tier). The AI tier is not needed for sync. (4) Rows are deleted with the account (task 223 follows).
- 2026-11-27T18:45:13Z [implementer-3] Built (commits 398aae9, f1ca189, 5dc6d94): migration 0006 (sync_state, sync_settings, sync_calendar_links, sync_sites, sync_saved_items, sync_list_items; PK (user_id,id), FK user cascade). Routes GET/POST /v1/sync/{settings,calendar-links,sites,saved-items,list-items} with requireSession -> recheckLapsedRenewal (new, src/lib/renewal-recheck.ts: refreshFromApple with RATE_LIMIT_APPLE_USER only for a lapsed-looking row when nothing is active; 503 when Apple cannot confirm) -> requireEntitlement (either tier). ai-gate.ts untouched. Rate-limit group sync (RATE_LIMIT_SYNC ns 19014, 120/60s). Full design in memory/architecture.md 'Sync (task 222)'.
- 2026-11-27T18:45:13Z [implementer-3] Merge rule: LWW per row by the phone's updatedAt held to server clock (min(updatedAt, now)); deletion wins a tie; compare inside the upsert. Tombstones null all content (link ciphertext erased); deletes of unknown IDs stored. Pulls page by a per-account revision counter bumped in the same D1 batch; cursor is opaque '<revision>.<floor>'; reset when revision below a floor that rose since. Tombstones: at most the live cap per table, none older than 90 days. Bounds: 10 links, 50 sites, 500 list items, 1000 saved items (cap inside each insert, per-row limit_reached), 100 rows/push + 64 KB, 200 rows/page, UTF-16 field caps with headroom. IDs: sites = UUIDv5(url), saved = UUIDv5(link) in ns 30e52bf9-b327-4203-8d86-34699adc1d77 (enforced, 400 otherwise); starter list items fixed bf5c04cb-06dd-55d8-9ea4-8d5a5d696974 / 91928e8f-224c-5416-8417-78246ee4e83f; untouched starters carry updatedAt 1600000000000.
- 2026-11-27T18:45:21Z [implementer-3] Calendar links: AES-256-GCM, SYNC_ENCRYPTION_KEY (base64 of 32 bytes; declared in src/env.d.ts; a placeholder line was added to the example environment file with the Edit tool and left uncommitted for the lead), AAD binds user+row; missing/malformed key or undecryptable value = fixed 503 sync_unavailable on the calendar-link routes only. Not synced: AI mode + interests (conservative until the user decides), Google tokens/connection, voiceIdentifier, this phone's AI search state, provider/cap fields, cache store. Spec NOT written (task 230): adds 10 operations getSync*/postSync* and 26 Sync* schemas; no change to existing paths from this task.
- 2026-11-27T18:45:21Z [implementer-3] tried: First cursor design (plain revision, reset when cursor>0 and below the purge floor) reset a pull from 0 on its own continuation pages whenever live rows were older than a dropped tombstone. Replaced by the cursor '<revision>.<floor>' (reset only when the floor rose since).
- 2026-11-27T18:45:21Z [implementer-3] Verified: npm test 'Test Files 27 passed (27) / Tests 2344 passed (2344)'; npx tsc --noEmit exit 0; local migration 0006 applied with wrangler d1 migrations apply --local. Swift generator not run on the new schemas (spec not regenerated by this task).
- 2026-11-27T18:45:21Z [implementer-3] status: in-progress → review
- 2026-11-27T19:06:29Z [implementer-3] criterion 1 met: Tests: one user never reads or writes another's rows; refused without a session and without an active entitlement; merge and deletion rules
- 2026-11-27T19:06:34Z [implementer-3] criterion 2 met: npm test and npx tsc --noEmit pass; spec and client regenerated; iOS builds
- 2026-11-27T19:06:45Z [implementer-3] review: PASS (reviewer, from clean git archive exports of 97a51ae). Criterion 1 verified: read and ran the isolation, gate (401/403/503), lapse-keeps-rows, merge, tombstone and cursor tests, plus throwaway probes: user B's pushes, deletions and purge under A's IDs (UUIDv5 starters included) leave A's pull identical and A's revision and floor unchanged; A's ciphertext copied into B's row gives a fixed 503 with no link; 20 racing pushes end at the latest time; 40 concurrent creates leave exactly 10 links; random push/delete/purge with paged pulls (sequential, and two concurrent pushers with a puller) converge. Criterion 2 (as replaced by the lead) verified: npm test 'Test Files 27 passed (27) / Tests 2344 passed (2344)' in two fresh exports, tsc exit 0, drizzle-kit 'No schema changes'; the spec change in the notes matches a scratch regeneration (10 operations, 26 Sync* schemas, no existing path changed by this task; the committed spec is also behind on /v1/discover and /v1/subscription/link from 224 and 228). Hard rule: ai-gate.ts and entitlements.ts untouched; the re-check records only Apple's answers and grants nothing. Non-blocking findings for the lead: (1) storage up to about 41 MB per account (one maximal saved item measured at 40,748 bytes, times 1000; notes cap 8000 against the phone's 2000), pull pages up to about 8 MB; (2) a row Apple never confirms keeps the account at 503 on every sync request and spends one Apple call each time, from the per-account budget shared with the link route and the AI gate; (3) the text and URL rules let C1 controls, U+2028, bidi overrides and lone surrogates through (a lone surrogate is stored as invalid UTF-8); (4) a pull from cursor 0 never resets, so the iOS client must sweep after every full pull, not only after reset; (5) the 503 text says nothing was changed, but the read after the batch can fail after commit; (6) limit_reached can be answered where stale is right when the same batch purges the newer tombstone; (7) no memory/decisions record for the merge rule, IDs and link storage; (8) D1's per-invocation query limit against a 203-statement batch was not checked (the account is on Cloudflare Free).
- 2026-11-27T19:07:49Z [lead] status: review → done
