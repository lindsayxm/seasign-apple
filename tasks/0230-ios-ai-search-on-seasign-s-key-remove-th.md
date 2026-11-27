---
id: 230
title: iOS: AI search on Seasign's key: remove the key screen, provider choice, Keychain key and cap slider; the Anthropic notice; the new discover call
status: backlog
owner: 
depends_on: [224]
created: 2026-11-27T16:40:41Z
updated: 2026-11-27T18:16:27Z
---

## Goal

Read plans/2026-11-27-two-tiers-and-own-ai-key.md, memory/decisions/2026-11-27-user-decisions.md and memory/decisions/2026-11-24-subscription-gate-and-ai-lapse-rule.md (the HARD RULE) first. After the API's discover change and sign-in exist. Remove the key screen, the provider choice, the stored Keychain LLM key (delete it from the Keychain once on upgrade of the app) and the daily-cap slider with the phone's own cap, and their tests (the user approved the deletions). The discover call sends the session token, no key and no provider; handle the new answers: 403 subscription_required, the daily limit with a kept result, 503. The AI section says 'AI search sends your interests to Anthropic's Claude.' and the first time AI search is turned on the person confirms once (stored; declining leaves it off). The hard rule: no request unless Subscribed, tier ai and signed in.

## Acceptance criteria

- [ ] Tests: no discover request for base, lapsed, free, unknown or signed-out; the confirmation gates the first turn-on; the daily-limit and kept-result answers are shown; no code path reads or writes an LLM key
- [ ] Screenshots of the AI section and the confirmation; xcodebuild test passes on both runtimes

## Relevant files

- ios/Seasign/AISearch
- ios/Seasign/Settings
- ios/SeasignTests

## What's been tried


## Log

- 2026-11-27T16:40:41Z [lead] created (backlog)
- 2026-11-27T17:37:53Z [lead] Lead: first step here is npm run openapi in api/ (task 224 deliberately left the spec unwritten so the iOS lane kept building), then the Swift client regenerates at build.
- 2026-11-27T18:16:26Z [lead] depends on: #14, #224 → #224
- 2026-11-27T18:16:27Z [lead] Lead: order changed. This task now comes BEFORE task 14 (sign-in): it regenerates the spec (which by then also holds the sync routes of task 222 and the link route) and makes the app compile again. Sign-in does not exist yet, so build the discover call on a session-token source that task 14 will fill: with no token, no request is sent (the hard rule's 'signed out' case), tested.
