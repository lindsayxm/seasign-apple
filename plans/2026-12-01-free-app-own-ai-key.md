# 2026-12-01: the app is free, AI search on the person's own key

The user's request (2026-12-01): "Let's go back to requiring the user to add their own AI Key for AI search ... then let's make the app free in the apple store". Answers to the lead's questions are in `memory/decisions/2026-12-01-free-app-own-ai-key.md`. This plan replaces `plans/2026-11-27-two-tiers-and-own-ai-key.md` and the subscription parts of `plans/2026-11-24-account-and-subscription.md`.

## What changes

| | before | now |
|---|---|---|
| Price | two subscriptions (2.99, 5.99 with AI search) | none. No in-app purchase, no paywall. Everything in Settings is open to anyone with a (free) account; the zip code needs none |
| AI search | Seasign's Claude key on the server, 5.99 tier, one search per account per UTC day | the person's own key, Anthropic or OpenAI, kept in the iPhone's Keychain, sent per request in `X-LLM-Key`; the phone's cap is back. The server needs no account for a search; the phone sends one only while signed in (see the section added later) |
| Accounts and sync | only after a purchase; sync needs an active subscription | free: Sign in with Apple, offered on first open and wherever a signed-out person tries to change settings (see the section added later); sync needs only a session. Limits per account unchanged (10 calendar links, 50 sites, 500 list items, 1000 saved items, 20 Listen links) |
| Morning refresh | sites of accounts with an active subscription | sites of any account, still at most 12 sites a run, never AI |

## The hard rule, replaced

Old: no AI on a lapsed subscription. New, chosen by the user: **Seasign never pays for AI.** The server holds no AI key and makes an AI call only with a key the person sent in that request.

- No code reads `ANTHROPIC_API_KEY` or any other server-side AI key; it is removed from the environment types and the example environment file.
- A request without a well-formed `X-LLM-Key` is refused before any outbound call. A test pins this.
- The key is never stored, logged, cached, synced or echoed, on the server or in sync. It lives only in the phone's Keychain.
- Every task that touches AI search keeps this, tests it, and has it checked in review.

## Build

Restore by reading the old files (`git show eb9125d^:<path>` for the API, `git show 6a432c2^:<path>` for the phone) and re-applying by hand. Do not revert those commits: `6a432c2` also added the session token and bearer middleware, and tasks 238 to 254 sit on top.

**API lane (one task after the other)**

1. `POST /v1/discover` on the person's key: `X-LLM-Key` header, `provider` `anthropic` or `openai`, no session, no D1, no KV, rate limit per IP as the other open `/v1` routes. The Gemini and Perplexity adapters stay removed. The AI gate, the daily reservation and the kept result go (`ai-gate.ts`, `ai-searches.ts`, `ai-use-marks.ts`). Model names checked against the providers' current documentation.
2. Subscriptions off the server: delete the App Store Server API check, the link route, the App Store notification handler, the re-checks and their tests. Sync needs only a session. The morning refresh selects sites of any account. `DELETE /v1/account` stays (Apple revocation stays). Database tables stay; no migration drops anything.

**Phone lane (one task after the other, one `xcodebuild` at a time)**

3. Subscriptions off the phone: the gate, popup, StoreKit code and test configuration deleted; every Settings section open; Sign in with Apple offered in the Account section; sync runs for a signed-in account. Parallel with the API lane; does not regenerate the spec.
4. After 1 to 3: regenerate the spec and client; AI search on the person's key: provider choice (Anthropic, OpenAI), the key screen, the Keychain store, the cap slider; the one-time confirmation names the chosen provider; `aiMode` and `aiInterests` still sync, the key and the provider do not.

## Added later on 2026-12-01: an account before changing settings (task 260)

The user's flow: download for free; on first open a prompt to create an account (Sign in with Apple), which can be skipped with "Not now"; after signing in every feature is available.

- Without an account: Today with the starter content, and the zip code can be set. Settings, "Add your calendar" and every other way to change settings ask the person to sign in.
- Signed out later or the session ended: the data on the phone stays and keeps showing; Settings is locked until they sign in again; AI search does not run.
- Google Calendar push keeps waiting for a session (task 238's rule), which now matches: connecting Google needs an account.
- This is the 2026-11-24 gate again with an account in place of a purchase. Reference: `git show 88413f9^:ios/Seasign/Subscription/SettingsGate.swift` and `SettingsCover.swift`. No purchase, no price, no restore.

## For the user

- New wording needs approval (each task lists its strings).
- App Store Connect: no subscription products are needed any more; the In-App Purchase key is not needed. The Sign in with Apple key and `BETTER_AUTH_SECRET` still are. `ANTHROPIC_API_KEY` must not be set.
- The terms page: interests are stored by Seasign for signed-in people; AI search sends interests to the provider the person chose, on their own key.
- Before submission: Apple's guideline on sharing data with third-party AI (not re-read by the lead).
