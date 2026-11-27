---
id: 227
title: API: Apple verification through the App Store Server API, two tiers, and the route that links a purchase
status: in-progress
owner: implementer-1
depends_on: [221]
created: 2026-11-27T16:40:41Z
updated: 2026-11-27T16:41:20Z
---

## Goal

Read plans/2026-11-27-two-tiers-and-own-ai-key.md, memory/decisions/2026-11-27-user-decisions.md and memory/decisions/2026-11-24-subscription-gate-and-ai-lapse-rule.md (the HARD RULE) first. Also memory/architecture.md 'Entitlements in the API (task 221)' and memory/notes/2026-11-24-storekit-research.md 'Server side'. Build: (1) a client for Apple's Get All Subscription Statuses, signed ES256 with the In-App Purchase key (reuse the signer in src/lib/apns.ts; no new dependency; secrets APPSTORE_KEY, APPSTORE_KEY_ID, APPSTORE_ISSUER_ID named in env.d.ts and .env.example placeholders only, never read by you); production host first, sandbox host on Apple's transaction-not-found error; fetch stubbed in tests. (2) Two products: technology.artisan.seasign.monthly (tier base) and technology.artisan.seasign.ai.monthly (tier ai); recordVerifiedSubscription accepts both; the check tells the tier; add a gate for 'active AND ai tier' beside requireEntitlement. Look up in sosumi whether an upgrade inside a subscription group keeps the original transaction ID and which field of Apple's answer is the current product, and what signedDate means for a status answer; note the findings; a renewal after a lapse and an upgrade must be stored, not answered stale. (3) POST /v1/subscription/link (session required): body = transaction ID and the purchase token (appAccountToken UUID). Bundle ID, product, environment, status, expiry, revocation and token are taken from Apple's answer, never from the phone; link only when the token equals Apple's, the bundle ID is ours and the product is one of the two; a transaction with no token is refused; sandbox counts the same as production and the row keeps its environment; a subscription already linked to another account answers a fixed error and is never moved. Missing Apple secrets answer 503. No debug path that accepts Xcode-signed transactions. Fixed error bodies, no-store, body cap, a rate limit, nothing of the token, transaction ID or key in logs. Regenerate the spec and the Swift client and make sure the iOS app still builds. Do NOT build the notifications handler or touch /v1/discover (later tasks).

## Acceptance criteria

- [ ] Tests with Apple stubbed: active base, active ai, expired, billing retry, grace, revoked, token mismatch, no token, wrong bundle ID, unknown product, not found in production then found in sandbox, Apple unreachable (503, nothing written), already linked to another account, upgrade base to ai, renewal after a lapse
- [ ] Every D1 query is scoped by the session user ID; no secret, token or transaction ID reaches a log line (a test or a grep shows it)
- [ ] npm test and npx tsc --noEmit pass; npm run openapi run, Swift client regenerated, the iOS app builds

## Relevant files

- api/src/lib/entitlements.ts
- api/src/lib/appstore.ts
- api/src/routes/subscription.ts
- api/test
- openapi/openapi.json

## What's been tried


## Log

- 2026-11-27T16:40:41Z [lead] created (todo)
- 2026-11-27T16:41:20Z [implementer-1] status: todo → in-progress — claimed by implementer-1
