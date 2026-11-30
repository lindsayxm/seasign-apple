# 2026-11-30: the user's answers to the decisions left open on 2026-11-27

The lead listed nine items with options; the user answered by number. The user also said: finish the features before deploying, so the deploy and the other "real" items (App Store Connect products, keys, secrets) wait.

- **Apple's consent-revoked notice ends that person's sessions (task 232).** Chosen ("A") over deleting the account and over ignoring the notice. The phone then asks the person to sign in again; their data and subscription stay. The lead applied the same to Apple's account-deleted notice (the person deleted their Apple Account): sessions end, data stays.
- **AI mode and interests sync between phones.** Chosen ("A") over keeping them on each phone. The server then stores a person's interests, so the terms page must say so (the user's to write). This ends the cautious choice made in task 222.
- **The sync limits stay:** 10 calendar links, 50 sites, 500 list items, 1000 saved items per account.
- **A second account signing in on a phone that has data receives that phone's rows (a merge), as built.** Chosen over asking at sign-in and over clearing the phone.
- **The morning refresh window stays 10:00 to 16:30 UTC**; Alaska and Hawaii get a slightly older first screen, and the feed refreshes when the app opens anyway.
- **The feed cache stays 30 minutes.**
- **Any AI search attempt uses up the day.** Chosen ("B") over the lead's recommendation and what task 224 built (a failed search gave the day back, at most twice). One account now causes at most 1 call to Anthropic per UTC day.
- **The lapsed read-only note does not mention the HUD color.**
- **X handles under SEA SIGNS (task 204) are not added now.**
- **For the session of 2026-11-30 only: test on the iPhone 17 simulator (iOS 27.2) only.** The user's words: "you dont need to complete extensive testing on every platform - we need to speed up development ... please focust testing on iphone 17 simulator for the duration of this session". So the iOS 18.3.1 run that AGENTS.md asks for was skipped for work from that point on; run it before a release.
- **All wording awaiting approval is approved** (the 95 strings the lead listed from `UpgradeWords`, the AI section, `AccountWords`, `SyncWords`, the two `notInUseNote` lines and the notes counter), with the lead's four suggested changes accepted: "AI search needs the plan with AI search." (was "AI search is part of the plan with AI search."); the one-time confirmation's message gains "Your interests are kept in your Seasign account."; "Notes are full (2,000 characters)" with the comma; and the three failed-search lines ending "Try again later." are to be redrafted by the lead once task 243 says which failures use up the day (the user's words: "you can update the suggested strings, all the other wording is approved").
