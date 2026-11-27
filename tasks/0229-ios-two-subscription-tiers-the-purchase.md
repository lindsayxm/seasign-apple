---
id: 229
title: iOS: two subscription tiers, the purchase token, and the popup with both prices
status: review
owner: implementer-2
depends_on: []
created: 2026-11-27T16:40:41Z
updated: 2026-11-27T17:15:51Z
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
- 2026-11-27T16:51:58Z [implementer-2] StoreKit experiment (iOS 27.2, SKTestSession, Seasign.storekit with ai.monthly 5.99 groupNumber 1 and monthly 2.99 groupNumber 2): groupLevel reads 1 for ai, 2 for base, so groupNumber is the level and 1 is the highest. Buying ai while on base takes effect at once: status has ONE entry, state subscribed, its transaction is the ai product (id 1, originalID 0 = same original transaction ID as the base purchase), renewal info currentProductID ai; the base transaction gets isUpgraded true and drops out of Transaction.currentEntitlements (only ai left). appAccountToken on each transaction equals the token passed with Product.purchase(options: [.appAccountToken]) for that purchase; the upgrade's transaction carries the upgrade purchase's own new token, not the first one. So the tier is read from the status entry's verified transaction productID, and no isUpgraded filtering is needed for status.
- 2026-11-27T17:02:34Z [implementer-2] Mutation check (iOS 27.2): with AIRule.mayRun changed to ignore the tier (state == .subscribed only), 18 tests in AISubscriptionRuleTests, SubscriptionWiringTests, SubscriptionModelTests failed (81 issues), among them theRuleAllowsOnlySubscribedOnTheAITier, theGateSendsNothingUnlessSubscribed(.base), aChangeNobodyWasToldAboutIsCaughtBeforeTheSend(.base), theProductionWiringSendsNothingUnlessSubscribed(.base), aBaseSubscriberNeverSendsUntilTheAITier, entriesThatDisagreeOnTheTierRunNoAI, aDebugStateWithoutTheAISampleNeverReachesAISearch (every debug standing). The rule was restored straight after.
- 2026-11-27T17:14:50Z [implementer-2] Done in 014af44. Tests: iPhone 17 / iOS 27.2: 'Test run with 1050 tests in 110 suites passed', '** TEST SUCCEEDED **', 0 '✘ Test'. iPhone 16 / iOS 18.3.1: 'Test run with 1050 tests in 110 suites passed', '** TEST SUCCEEDED **', 0 '✘ Test'. The only discover sender is AISearchModel.run (grep '.discover(' in ios/Seasign), gated by AIRule.mayRun on the fresh read. Screenshots (iPhone 17, Debug): free popup with both prices (-debugSubscription free -debugOpenSettings YES) and the AI section for a base subscriber (-debugSubscription base -debugAI YES -debugOpenSettings YES), in the implementer's scratchpad. Implementer's choices the brief did not settle: a Subscribed entry for an unknown product (or none) is Unknown for everything, not just no-AI; subscribed entries that disagree on tier are base; -debugSubscription subscribed, and -debugAI/-debugOpenSettings without a named state, mean ai; the price-less AI section line 'AI search is part of the plan with AI search.' and its TRY AGAIN are unapproved wording; the old price line became 'Renews monthly until you cancel.' beside the two priced buttons; a product that does not load gets no button (no hard-coded price); gate.note shows in both the AI section and the Subscription section; architecture.md got a task 229 bullet. Not verified: real App Store and sandbox behaviour; whether an upgrade made from Apple's Manage Subscription sheet (outside the app) carries a token; a Release build was not compiled. Follow-ups: AGENTS.md STACK row still says one monthly product; architecture.md bullets for 215 to 217 still describe the one-product rule and UPGRADE NOW.
- 2026-11-27T17:14:50Z [implementer-2] status: in-progress → review
- 2026-11-27T17:15:51Z [lead] Lead: both screenshots viewed (Free popup with both priced buttons; AI section for a base subscriber with the approved line and ADD AI SEARCH). They match the approved wording. Unapproved wording to show the user: 'AI search is part of the plan with AI search.' when the price does not load; the price line is now 'Renews monthly until you cancel.'
