# 2026-11-27: two prices, AI search on Seasign's own key, and how the server checks a subscription

Approved by the user on 2026-11-27, answer by answer; the answers are in `memory/decisions/2026-11-27-user-decisions.md`. This plan replaces the AI and pricing parts of `plans/2026-11-24-account-and-subscription.md` and fills in its phase B item 2 (how Apple's data is verified). Everything else in that plan stands: purchase first, then Sign in with Apple; Settings behind a subscription; the zip code free.

## What changes

| | before | now |
|---|---|---|
| Price | one product, 2.99 a month | two products in one subscription group: `technology.artisan.seasign.monthly` at 2.99 and `technology.artisan.seasign.ai.monthly` at 5.99 |
| AI search | on the user's own provider key (four providers), sent in `X-LLM-Key` | on Seasign's own Claude API key (`ANTHROPIC_API_KEY`, a Worker secret the user sets), Claude Haiku 5.5, for the 5.99 tier only |
| Limit on AI | a slider on the phone | 1 search per account per day, counted by the server; a monthly spend limit the user sets in the Anthropic Console |
| Who may search | anyone with a key and a Subscribed phone | a signed-in account whose entitlement is active and is the AI product, checked by the server on every search |

## The hard rule, restated

No AI on a subscription that is not active, ever. It now protects the project's own money, so the server is the enforcer and the phone's rule is the second line.

- `POST /v1/discover` runs only with a session, an active entitlement and the AI product. Anything else is refused before Anthropic is called.
- Grace period, billing retry, expired, revoked, no row, an unknown product or state: not active.
- Before a search the server asks Apple again when its record was last confirmed more than an hour ago. If Apple cannot be reached the answer is 503 and nothing is sent to Anthropic.
- A missing `ANTHROPIC_API_KEY` or missing Apple secrets answer 503. The key is never logged.
- Every task that touches discover, the entitlement or the tier keeps this, tests it, and has it checked in review.

## How the server checks a subscription (App Store Server API)

1. At purchase the phone creates a random UUID and passes it as the purchase's `appAccountToken`. Any phone on the buyer's Apple ID reads it back from the StoreKit transaction.
2. After sign-in the phone calls the link route with the transaction ID and the token.
3. The Worker asks Apple for that subscription's current status (production host first, the sandbox host when Apple says the transaction is not found there), signed with the In-App Purchase key (ES256, the signer the APNs sender already has).
4. The bundle ID, product, environment, status, expiry, revocation and token are all taken from Apple's answer, never from the phone. The Worker links only when the token matches, the bundle ID is ours and the product is one of the two. A transaction with no token is refused.
5. A sandbox subscription counts the same as a real one; the row keeps its environment.
6. One Apple subscription belongs to the first account that links it and is never moved.
7. An App Store Server Notification is only a signal: the Worker reads the original transaction ID from it, and if that ID is already linked, asks Apple and records the answer. Unknown IDs are answered 200 and dropped. The endpoint has a body cap and a rate limit and cannot be used to make the Worker call Apple for arbitrary IDs.

Secrets, all set by the user and never seen by the agent: the In-App Purchase key with its key ID and issuer ID; `ANTHROPIC_API_KEY`; a Sign in with Apple key (for revoking access at account deletion); `BETTER_AUTH_SECRET`.

## The daily limit

- One AI search per account per UTC day, reserved in D1 in one statement before Anthropic is called, so two requests at once cannot both pass.
- The reservation is given back only when Anthropic returned no billable answer (a network failure or an error status).
- The day's result is kept for the account; a second request the same day gets the kept result, marked as such, and costs nothing.
- The phone's slider and its own cap go away.
- The morning refresh (task 225) never runs AI.

## On the phone

- The subscription state gains a tier: base or AI. AI search needs Subscribed and the AI tier; everything else needs Subscribed.
- The popup offers both prices: SUBSCRIBE — $2.99 A MONTH and WITH AI SEARCH — $5.99 A MONTH (prices always the products' own). A base subscriber sees "AI search is part of the $5.99 plan." with ADD AI SEARCH in the AI section.
- The key screen, the provider choice, the Keychain key and the cap slider are removed, with their tests.
- The AI section says "AI search sends your interests to Anthropic's Claude.", and the first time AI search is turned on the person confirms it once.
- Other answers of the day: a lapsed subscriber may change the HUD color; the "can't check" popup gets VIEW SETTINGS; a tap on "Add your calendar... ↑" opens Settings (the popup when not subscribed); sessions last 90 days sliding; account deletion asks for Sign in with Apple once more so the server can revoke access.

## Order of work

API lane, one task after another (they share the entitlement code and the migrations):

1. Apple verification, the two tiers and the link route.
2. Notifications and the re-check with Apple.
3. Discover on Seasign's key: the AI-tier gate, the daily limit, the three other adapters removed (changes the spec).
4. Sync (task 222), account deletion with revocation (223), the morning refresh (225).

A second API lane on other files: the account follow-ups with the 90-day session (task 226).

Phone lane, one task after another (one `xcodebuild` at a time):

1. Two tiers, the purchase token, the popup with both prices.
2. The Settings follow-ups with the day's answers (task 220).
3. Sign in with Apple, linking, sync, deletion (task 14), after the API's link route.
4. AI search on Seasign's key (after API step 3 and sign-in).

## Not verifiable until the deploy and App Store Connect

Real Apple answers, real notifications, a real upgrade from 2.99 to 5.99 (whether the original transaction ID is kept is checked in Apple's pages by the first API task and confirmed in the sandbox later), whether a subscription restarted from the App Store's settings keeps its token, the real cost of a search, and the Console spend limit. All are tested with mocks until then.

## For the user to do

- App Store Connect: the subscription group with both products; the In-App Purchase key; the Sign in with Apple key.
- Secrets for local dev and production; a monthly spend limit in the Anthropic Console.
- The terms page: a sentence that AI search sends interests to Anthropic.
- Before submission: re-read Apple's guideline on sharing data with third-party AI (the lead did not re-read it on this date).
