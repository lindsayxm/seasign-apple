---
id: 258
title: iOS: AI search on the person's own key (Anthropic or OpenAI): key screen, Keychain, cap slider; spec and client regenerated
status: in-progress
owner: implementer-2
depends_on: [255, 256, 257]
created: 2026-12-01T14:28:30Z
updated: 2026-12-01T15:28:55Z
---

## Goal

Follow plans/2026-12-01-free-app-own-ai-key.md, phone item 4, and the hard rule in AGENTS.md (Seasign never pays for AI). First regenerate openapi/openapi.json (npm run openapi in api/) for the API changes of tasks 255 and 256 and make the app build against it. Then AI search runs on the person's own key: restore by reading 'git show 6a432c2^:<path>' (ios/Seasign/AISearch/APIKeyStore.swift, AIRules.swift, AISearchModel.swift, AISettingsSection.swift and their tests) and re-applying by hand; do not revert commits, and keep the session token and bearer code that 6a432c2 added. Provider choice of two (Anthropic, OpenAI), the key screen, the key in the Keychain (per phone, this device only, never synced, never logged, never in SwiftData or UserDefaults), the cap slider as before. The server's one-a-day limit, the kept result and the refusal-day code go. No account is needed for AI search. The one-time confirmation before interests are sent stays and names the chosen provider; changing provider asks again. aiMode and aiInterests still sync; the key and the provider choice do not; a phone that received Let AI Search by sync but has no key or has not confirmed shows a line saying what to do here (replace AIConfirmHereNotice accordingly). The key is sent only in X-LLM-Key to POST /v1/discover. SwiftData changes additive only. Draft new wording and list every new or changed string in the task notes for the user's approval. Test on the iPhone 17 simulator only (unit tests only, never launch the app there); screenshots only on the 'T218 Test' simulator (UDID 82EABBFC-8804-41A0-BFCF-11084BC77A82); never touch the iPhone 16 Pro Max. No real provider call in any test.

## Acceptance criteria

- [ ] No search request is made without a key in the Keychain and the one-time confirmation for the chosen provider (tests); the key appears in no log, SwiftData, UserDefaults or sync payload (tests)
- [ ] The provider choice offers exactly Anthropic and OpenAI; the cap slider limits searches as before 2026-11-27 (tests)
- [ ] openapi/openapi.json regenerated; xcodebuild test on iPhone 17 passes (Test run ... passed, ** TEST SUCCEEDED **, no '✘ Test' lines); screenshots of the AI section and the key screen from the T218 Test simulator

## Relevant files

- ios/Seasign/AISearch
- ios/Seasign/Store/Keychain.swift
- ios/Seasign/API/SeasignAPI.swift
- ios/Seasign/Settings
- ios/SeasignTests
- openapi/openapi.json

## What's been tried


## Log

- 2026-12-01T14:28:30Z [li] created (todo)
- 2026-12-01T15:28:55Z [implementer-2] status: todo → in-progress — claimed by implementer-2
