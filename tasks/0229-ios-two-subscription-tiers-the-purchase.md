---
id: 229
title: iOS: two subscription tiers, the purchase token, and the popup with both prices
status: in-progress
owner: implementer-2
depends_on: []
created: 2026-11-27T16:40:41Z
updated: 2026-11-27T16:41:20Z
---

## Goal

Read plans/2026-11-27-two-tiers-and-own-ai-key.md, memory/decisions/2026-11-27-user-decisions.md and memory/decisions/2026-11-24-subscription-gate-and-ai-lapse-rule.md (the HARD RULE) first. Also memory/notes/2026-11-24-storekit-research.md and memory/architecture.md on tasks 215 to 218. (1) Two products in one subscription group in the StoreKit test configuration: technology.artisan.seasign.monthly 2.99 and technology.artisan.seasign.ai.monthly 5.99 (the higher level of service). (2) The subscription state gains a tier (base or ai), read from the verified transaction's product ID; an unknown product is not Subscribed for AI. The ONE AI rule function answers yes only for Subscribed AND tier ai; base, lapsed, free, unknown: no request is sent and AI-found feed items are hidden as today. Debug: -debugSubscription and the Debug chips can set the tier for the gate and Settings only, never AI search, a purchase or a restore. (3) Every purchase passes a new random UUID with Product.PurchaseOption.appAccountToken; add a function that reads the token and transaction ID back from the current verified transaction (for the later link call). (4) The popup offers both prices with the approved wording (description; SUBSCRIBE — price A MONTH; WITH AI SEARCH — price A MONTH; prices always the products' own); a base subscriber sees 'AI search is part of the $5.99 plan.' (price from the product) with ADD AI SEARCH in the AI section, which buys the ai product (an upgrade). Lapsed popup offers both too. Do NOT remove the key screen, provider choice or cap slider (a later task, after the API changes) and do not touch the generated API client.

## Acceptance criteria

- [ ] Tests (SKTestSession, serialized): buy base, buy ai, upgrade base to ai, lapse of each, refund; the AI rule is no for base and for every not-Subscribed state and no request is sent; the purchase carries a token and it is read back
- [ ] Simulator screenshots of the Free popup with both prices and of the AI section for a base subscriber
- [ ] xcodebuild test passes on iPhone 17 / iOS 27.2 and iPhone 16 / iOS 18.3.1

## Relevant files

- ios/Seasign/Subscription
- ios/Seasign/AISearch
- ios/Seasign/Settings
- ios/SeasignTests

## What's been tried


## Log

- 2026-11-27T16:40:41Z [lead] created (todo)
- 2026-11-27T16:41:20Z [implementer-2] status: todo → in-progress — claimed by implementer-2
