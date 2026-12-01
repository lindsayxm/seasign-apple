# 2026-12-01: the app is free; AI search on the person's own key; a new hard rule

The user's words: "Let's go back to requiring the user to add their own AI Key for AI search - you've developed this previously so you may be able to restore it from previous commits or memory then let's make the app free in the apple store". Plan: `plans/2026-12-01-free-app-own-ai-key.md`.

The user's answers to the lead's questions:

- **Free means no subscriptions at all.** Both subscriptions and the paywall are removed; every part of Settings is open to everyone. Rejected: keeping one paid tier.
- **Accounts and sync stay, free.** Anyone can sign in with Apple and sync. Rejected: the lead's recommendation to turn them off (phone-only data, no server cost).
- **Providers:** "keep anthropic and open ai - get rid of the others". Gemini and Perplexity do not come back.
- **The hard rule "no AI on a lapsed subscription" is replaced by: Seasign never pays for AI.** The server holds no AI key and makes an AI call only with a key the person sent in that request. Tested and checked in review on every AI task. This ends `memory/decisions/2026-11-24-subscription-gate-and-ai-lapse-rule.md` and the AI parts of the 2026-11-27 decisions (two tiers, Seasign's key, one search a day).
- **Unused subscription files may be deleted** (the paywall popup, StoreKit code and test configuration, the server's App Store check, link route, notification handler, their tests). Database tables stay.
- **Testing for this work: iPhone 17 simulator only**, screenshots on the T218 Test simulator. The iOS 18.3.1 run stays owed before a release (task 253).

Later the same day the user changed the account rule. Their words: "an account should be required before updating settings (including adding a calendar) so the flwo should be user goes to app store, downloads the app for free, on first open they should be prompted to create an account - after creating an account all features are available. the wording you asked for approval on is fine on #257". Their answers to the lead's questions:

- **The first-open prompt can be skipped with "Not now".** The person then sees Today with the starter content; Settings and "Add your calendar" ask them to sign in. Rejected: forcing sign-in before anything is usable (an App Review risk).
- **The zip code stays free**, as before; everything else in Settings needs an account.
- **Signed out later (or the session ended): data stays on the phone and keeps showing; Settings locks until they sign in again; AI search stops.** Rejected: going back to the starter state.
- **Wording from task 257 approved:** the section title "Account", "Your account keeps your settings on all your devices." above the sign-in button, and the delete-account confirmation without the subscription sentence.

- **Wording from task 258 approved** ("wording is approved"): "Choose a provider and add your API key below to let AI search."; "AI search sends your interests to Anthropic." (and OpenAI, and "the provider you choose"); the confirmation alert "Send your interests to <Provider>?" with its message; "To use Let AI Search on this iPhone, choose a provider and add your API key below." and "..., add your API key below."; "Choose a provider to add its API key."

This also settles the lead's open question on Google Calendar push: connecting Google needs an account, so push waiting for a session stays as it is. Built by task 260.

The lead's calls (told to the user, not asked):

- The cap slider on the phone comes back and the one-search-a-day limit goes, since the person pays for their own searches.
- Per-account sync limits stay as they are.
- The morning refresh covers sites of any account, still at most 12 sites a run.
- AI mode and interests still sync; the key and the provider choice stay on each phone.
- The one-time confirmation before interests are sent stays and names the chosen provider.
