---
id: 244
title: API: sync AI mode and interests (settings keys)
status: review
owner: implementer-3
depends_on: []
created: 2026-11-30T22:42:44Z
updated: 2026-11-30T23:05:03Z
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

- Encrypting empty interests with the calendar-link decrypt check (bytes.length <= IV+16) failed: an empty plaintext seals to exactly IV+tag, so cleared interests came back as 503. Relaxed the check to < IV+16. Also: Zod 4.6 .max() counts code points, not UTF-16 units, so text(0, 8000) alone let 4001 emoji (8002 units) through; added a .length refine for aiInterests.

## Log

- 2026-11-30T22:42:44Z [li] created (todo)
- 2026-11-30T22:42:48Z [implementer-3] status: todo → in-progress — claimed by implementer-3
- 2026-11-30T23:00:59Z [implementer-3] Keys for the phone task (POST/GET /v1/sync/settings, same shape as zip/hudHue/hudLightness: {value, updatedAt}, last writer wins per key, time held to the server clock, equal time = stale): (1) aiMode: value is the phone's AIMode raw value, exactly "my_list" or "ai_search"; NOT nullable (phone nil aiModeRaw = send "my_list"). (2) aiInterests: value is the interests text exactly as typed (Settings.aiInterestsText), a string of 0 to 8000 UTF-16 units (INTERESTS_MAX_UTF16; units really counted: Zod's .max counts code points, so an extra .length refine), passing the same hidden-character rule as other synced text (tab/LF/CR allowed; ZWNJ/ZWJ only after a letter/mark or between text characters; subdivision-flag tags allowed); NOT nullable (nil = send ""); empty string allowed and round-trips. Cap reasoning: the phone uses at most 20 interests of at most 400 UTF-16 units as sent, so 8000 holds them; any parsed list joined with ', ' is at most 20x160+38 = 3238 units. A bad value of either key makes the whole settings push a 400 (fixed body, nothing stored).
- 2026-11-30T23:01:04Z [implementer-3] Encryption: aiInterests is encrypted at rest with SYNC_ENCRYPTION_KEY (AES-256-GCM, new IV per write, stored as the JSON string "v1.<base64>" in sync_settings.value), additional data seasign-sync-setting:v1:<user>:aiInterests (own domain, so it does not open as a calendar link, in another account, or another setting). sync-crypto.ts: shared seal/open, new encryptSyncSetting/decryptSyncSetting and syncEncryptionKey alias; calendar-link AD unchanged; decrypt now accepts exactly IV+tag (empty text, cleared interests). aiMode is stored plain (not personal). Without the key (or malformed): a settings push carrying aiInterests is 503 sync_unavailable and stores nothing (not even other keys in it); a push without it works; a pull is 503 only while aiInterests is stored; a stored value that does not decrypt (other key, moved row, plain text) is 503. Nothing logs the text. No migration (sync_settings.value is free text, no key CHECK). Nothing in api/src reads sync_settings except the sync store and account deletion; /v1/discover still takes interests from its own body.
- 2026-11-30T23:01:10Z [implementer-3] For the phone task: add aiMode and aiInterests to SyncSettingKey and SyncLocal.settings()/take(); change times (e.g. Settings.aiModeChangedAt / aiInterestsChangedAt, nil = SyncTime.starter) stamped by AISearchModel.store(mode:) and setInterests; the pushed interests copy cleaned by SyncText.clean and held tooLong over 8000 UTF-16 units (never cut); regenerate the spec (getSync/postSyncSettings gain the two keys; aiMode is a string enum, aiInterests a string, neither nullable). A pulled ai_search must never start a search or skip the per-phone aiSharingConfirmed (not synced on purpose) or the subscription/precondition checks; taking it only sets the stored choice. On take, keep the phone's rule: ai_search with no parsed interests reads as my_list (the two keys merge independently, so a phone can pull ai_search before the interests). A 503 sync_unavailable on settings while interests are dirty would block zip/hud settings on a server without the key: back off as for other 503s.
- 2026-11-30T23:01:11Z [implementer-3] tried: Encrypting empty interests with the calendar-link decrypt check (bytes.length <= IV+16) failed: an empty plaintext seals to exactly IV+tag, so cleared interests came back as 503. Relaxed the check to < IV+16. Also: Zod 4.6 .max() counts code points, not UTF-16 units, so text(0, 8000) alone let 4001 emoji (8002 units) through; added a .length refine for aiInterests.
- 2026-11-30T23:05:03Z [implementer-3] Verified: npx tsc --noEmit clean. test/sync-ai-settings.test.ts 18 tests pass; test/sync.test.ts 60 pass. Full npm test under load average 54-113 (other implementers running): 2136 passed, 5 failed + 5 files with 60 s hook timeouts (calendar-day, calendar, discover-adapters, feed, google-create, rate-limit, one sync.test bounds test at 5 s); all 8 of those files rerun together: 537/537 pass, so timeouts from load, none from this task. No migration. Commit 4180f72.
- 2026-11-30T23:05:03Z [implementer-3] status: in-progress → review
