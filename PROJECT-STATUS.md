# PROJECT STATUS

Append-only. One dated entry per development session, added at the end by the `session-wrap-up` skill. The newest entry is last; the next session starts from it. Earlier entries are never edited.

Entry format:

    ## YYYY-MM-DD — one-line summary

    - Done: what was finished, with task IDs
    - In flight: what is partly done
    - Next: what the next session should pick up first
    - Notes: blockers, open questions, links to plans/ or memory/

---

## 2026-11-15 — v1 planned; scaffold, sky, Today scene, calendar API and Do/Get done; feed API and calendar screen in review

- Done:
  - Planning: v1 plan agreed and saved as `plans/2026-11-15-v1-build.md`; product decisions in `memory/decisions/2026-11-15-v1-product-decisions.md`; `BUILD.md`, `AGENTS.md`, `memory/architecture.md` and the skills updated (#1). Board holds tasks 1–19.
  - #2 scaffold of `api/`, `openapi/`, `ios/`; identity comes from `app-identity.xcconfig` (test values `com.example.seasign`, empty team). #15 scaffold follow-ups. #16 API tests moved to `@cloudflare/vitest-plugin`.
  - #3 `GET /v1/sky` (zip → weather, sun, moon via Open-Meteo).
  - #4 design system, Today screen and living scene, zip in Settings. #17 polish from its review (stale-cache rule, horizon crossing, two local stores, iPhone-only, VoiceOver labels).
  - #5 `POST /v1/calendar/events` with the shared `safeFetch` helper; three review rounds; ical.js now parses only.
  - #10 Do/Get list (device only).
  - Last verified state: API `npm test` 1,299 passed and `npx tsc --noEmit` clean (implementer, at `8b3b362`); iOS 149 tests passed on iPhone 16 / iOS 18.3.1 (lead, before the last spec change).
- In flight:
  - #7 `POST /v1/sites/resolve` and `POST /v1/feed`: in `review`. First review found unbounded parser memory and other issues; the rework is committed (`aa849b1`, `37cbee4`, `8b3b362`) but the second review has NOT been run, and the iOS build has not been rerun against the changed spec (`published` not nullable, `dateSource` two values, resolve returns `linkCount`).
  - #6 calendar links in Settings and next three events on Today: in `review`, criteria 2–4 ticked. Criterion 1 is open: the add-link path is proven only with stub responses; it needs a live check with a real calendar link pasted in the Simulator while `npx wrangler dev` runs in `api/`.
- Next:
  1. The user is changing the models used by the `implementer` and `reviewer` agents; confirm that is done before delegating.
  2. Second review of #7, then rerun `xcodebuild ... test` on both runtimes and close it.
  3. #8 (sites and categories in Settings, real headlines on Today, reading view), then #9; #11 (AI search API) can run alongside #8; then #12.
  4. #18 (calendar memory bound) and #19 (per-IP rate limiting) before any deploy.
- Notes:
  - The user is iterating on the design: keep visual polish and screenshot matching light on UI tasks; keep full review for logic, data safety and API security.
  - Open questions for the user: move calendar links from SwiftData to the Keychain (lead recommends yes); honour the phone's 24-hour setting for event times; keep or drop the carry-over of a calendar's events after a network failure; whether titles of private events should be hidden.
  - Nothing is deployed and no cloud resource exists. `/v1/feed` will need the Workers Paid plan. #13 and #14 wait on the Apple Developer account.
  - Build notes: `xcodebuild` needs `-skipPackagePluginValidation`, and `name=iPhone 16` needs `OS=18.3.1`; build per runtime. The `npx -y npm@11 install` row in the `AGENTS.md` CLI table overstates the problem: plain `npm install` worked for three package changes; correct that row with the next docs change.
  - The Mac's disk was nearly full during the session (about 30 GB free at last check). Session screenshots are under `/private/tmp` and will not survive a reboot.
  - Implementation decisions from this session: `memory/decisions/2026-11-15-build-decisions.md`.

## 2026-11-16 — every v1 screen and route built and reviewed; two live checks need the user; sign-in and sync wait on the Apple account

- Done:
  - #7 `POST /v1/sites/resolve` and `POST /v1/feed` closed after its final review round (bounded parser memory, text-run cap, 64 KB body cap).
  - #8 followed sites with categories in Settings, real headlines on Today, reading view. #9 7-day History (`>>`) and Saved (asterisk) with search, category filter and notes.
  - #11 `POST /v1/discover`: AI search through the user's own key, four provider adapters (Anthropic, OpenAI, Gemini, Perplexity). #12 AI settings, key in the Keychain, daily cap, blended and labelled feed. #21 hardening from the #12 review.
  - #18 and #22 calendar memory bounds (ical.js is handed only lines we have already counted; RDATE periods counted).
  - #19 per-client-IP rate limits on the open `/v1` routes with the Workers Rate Limiting binding (`ratelimits` in `api/wrangler.jsonc`). #24 the app handles the API's own 429 on discover, sky, calendar, sites and feed.
  - #23 event times follow the phone's 24-hour setting; AI headlines alternate with the user's own on Today ("every other").
  - #25 a fresh install starts with zip 60611 (Chicago); `SkyStore.defaultZip`, written only when the settings row is first created.
  - #20 criterion 1: discover review fixes L1–L6.
  - Config: lead session on Fable 5.2, `implementer` and `reviewer` on Opus 5.5 (`c628e56`).
  - Last verified state: API `npm test` 1,613 passed and `npx tsc --noEmit` clean; iOS 380 tests passed on iPhone 16 / iOS 18.3.1 and iPhone 17 / iOS 27.2 at `f922c70`. Working tree clean.
- In flight:
  - #6 (in `review`, 3 of 4 criteria): needs a live check with a real calendar link pasted by the user in the Simulator while `npx wrangler dev` runs in `api/`.
  - #20 (released to `todo`, 1 of 2 criteria): real-key smoke tests of the four providers. The user enters their own key in the Simulator; it is never given to the agent, logged or committed. Test Gemini first: its Interactions API may return no result URLs for a JSON-only answer (M1 in the task), in which case items must be matched to `url_citation` annotations.
- Next:
  1. With the user present: the #6 live calendar check, then the #20 smoke tests. Close both.
  2. Ask the user the two open questions under Notes, and create tasks from the answers.
  3. The user's design iteration on the Today scene and screens, when they bring changes.
  4. #13 and #14 (auth, D1 tables, sync, account deletion, Cron refresh) once the Apple Developer account is approved; then put the real bundle ID and team in `app-identity.xcconfig`.
- Notes:
  - Not verified anywhere: nothing is deployed and no cloud resource exists (D1 and KV IDs in `api/wrangler.jsonc` are placeholders). No AI search has run against a real provider. The rate limiter keys on `CF-Connecting-IP`, so it is unproven until deployed. The 24-hour switch was tested in unit tests, not on a device. The Chicago default was not seen on screen, because both simulators already hold a saved zip; delete the app from a simulator to see it.
  - Before any deploy (ask the user first): Workers Paid plan (needed by `/v1/feed`), pricing of the rate-limit binding, a burst test after deploy, and a check that logs never record `X-LLM-Key` or calendar links. See `memory/decisions/2026-11-16-rate-limits-and-deploy-limits.md`.
  - Open questions for the user: move calendar links from SwiftData to the Keychain (lead recommends yes, a link is a credential); whether titles of private events should be hidden. The `/statusline` setup from the first session was never chosen.
  - The user is still iterating on the design: keep visual polish and screenshot matching light on UI tasks; keep full review for logic, data safety and API security.
  - #25 was implemented and closed by the lead without a separate reviewer (one line of behaviour plus three tests).
  - Still to correct: the `npx -y npm@11 install` row in the `AGENTS.md` CLI table overstates the problem; plain `npm install` has worked.
  - Test output: filter `xcodebuild` output with `^✘ Test |^\*\* TEST|^✔ Test run`; the `LocalStore` tests print CoreData "error" lines that are not failures.
  - The Mac's disk is nearly full; builds use the default DerivedData.
  - User decisions from this session: `memory/decisions/2026-11-16-user-decisions.md`.

## 2026-11-16 (later) — calendar live check passed; six look-only design versions in `design-ideas/`, v6 being refined

- Done:
  - #6 closed: the user pasted a real Google secret iCal link in the Simulator against local `wrangler dev`; events loaded, and the link did not appear in the server log.
  - #26–#33: `design-ideas/` created (rules in `design-ideas/README.md`, row added to `AGENTS.md`), with `v1-original/` (12 Simulator screenshots and a web page of the current look), `v2-halo/`, `v3-cyclo/`, `v4-cartography/`, `v5-hud/`. Each has an animated `index.html`, twelve stills and a README. The user's references are in `design-ideas/ref-img/<same name>/`.
  - #34–#44: `v6-hud2/`, the version the user is refining: rotating portal ring, beams, swirling star dust, sun and moon on a low arc inside the ring, weather inside it, warm accents by day and cool at night, buttons in a column at the right.
  - No file under `ios/` or `api/` changed. Working tree clean at the wrap-up commit.
- In flight:
  - #20 (in `todo`, 1 of 2 criteria): real-key provider smoke tests, on hold because the user has no Gemini key yet.
  - v6 has no open task; the user is expected to bring more changes.
- Next:
  1. Continue v6 when the user returns. Read `memory/notes/2026-11-16-design-ideas.md` first: it lists what is settled, how stills are rendered, and the random-number pitfall.
  2. When the user picks a design, create tasks to build it in `ios/`; nothing from `design-ideas/` is in the app yet.
  3. #20 when the user has provider keys; #13 and #14 when the Apple Developer account is approved.
- Notes:
  - The agent cannot watch the mockup animations. Every motion change was checked by comparing still frames a few seconds apart, and speeds were set by number.
  - v6's soft-light pass uses the canvas `filter` property; browsers without it show a sharper picture.
  - Open questions for the user: should v6's beams follow the warm-by-day, cool-at-night rule; should v2–v4 get the app's real settings, list and saved symbols; move calendar links to the Keychain (lead recommends yes); hide titles of private events.
  - Tasks #34 and later were closed by the lead without a separate reviewer (look-only mockups). #34's acceptance line was not saved as a checkbox, so it shows done with none ticked.
  - The local API server started for the #6 check was stopped at wrap-up. The iPhone 17 simulator was last launched with a forced moonset scene; a normal relaunch restores the real sky.
  - Still to correct: the `npx -y npm@11 install` row in the `AGENTS.md` CLI table overstates the problem.

## 2026-11-17 — `design-ideas/v7-firmament/` built and refined over many rounds; landing page of all versions added

- Done:
  - #45–#97: `design-ideas/v7-firmament/`, made from v6 without the portal ring and beams, then refined step by step with the user. Open sky of slow stars, horizon at y 376, sun and moon on a low path and far larger at rise and set, day, sunrise and sunset sky gradients, reworked header (left-aligned with the clock, temperature only, 12-hour event times), serif article titles without numbers, flat buttons on a see-through panel, `∀` button for all publications, gulls once a minute. Twelve stills re-rendered at each step.
  - #98: `design-ideas/v0-version-landing-page/`: one page with a thumbnail per version (v1–v7) that opens it.
  - `design-ideas/README.md` lists v7 and the landing page. No file under `ios/` or `api/` changed. Working tree clean at the wrap-up commit.
- In flight:
  - #20 (in `todo`, 1 of 2 criteria): real-key provider smoke tests, still on hold until the user has provider keys.
  - v7 has no open task; the user is expected to bring more changes.
- Next:
  1. Continue v7 when the user returns. Read the 2026-11-17 section of `memory/notes/2026-11-16-design-ideas.md` and `design-ideas/v7-firmament/README.md` first: they list what is settled and what the user tried and rejected.
  2. When the user picks a design, create tasks to build it in `ios/`; nothing from `design-ideas/` is in the app yet.
  3. #20 when the user has provider keys; #13 and #14 when the Apple Developer account is approved.
- Notes:
  - The agent cannot watch the animations. Motion (stars, gulls, the sun's rippling line) was checked only by comparing frames at different times.
  - In v7 the drawn line of the sun and moon's path is switched off by the user's request to see the look without it (`?arc` shows it). The user has not said whether it stays off.
  - Open questions for the user: keep the path line off or bring it back; whether the fainter second ripple line round the sun stays; the 150 points now free below the last title (more titles or more spacing); the older ones (v6 beam colours, real symbols in v2–v4, calendar links to the Keychain, hiding private event titles).
  - The landing page's thumbnails are copies of each version's mid-day and mid-night stills and must be remade when a version's stills change.
  - The user added `left-justification.png` and `reading.png` to `design-ideas/v7-firmament/`; both were committed with the stills. `reading.png` has not been opened or used.
  - The headless-Chrome helper scripts are in the session scratchpad and will not survive; the notes file says how to rewrite them.
  - Tasks #45–#98 were closed by the lead without a separate reviewer (look-only mockups).
  - Still to correct: the `npx -y npm@11 install` row in the `AGENTS.md` CLI table overstates the problem.

## 2026-11-19 — Today design v11 built in the app; refresh rules; Google Calendar through sign-in started (API routes, app sign-in, notification API), nothing deployed

- Done:
  - #99–#144 (2026-11-18): look-only rounds `design-ideas/v8-lemuria/`, `v9-pangea/`, `v10-simplify/`, `v11-artemis/` and v7 tweaks. The user chose v11 for Today.
  - #145–#147: v11 built in `ios/` (scene, overlay, follow-ups). Spec: `plans/2026-11-18-today-v11.md`.
  - #148, #149: the rise/set tag removed, wind line always shown, no AI mark on Today titles; v11 mockup, four stills and the plan updated to match (`memory/decisions/2026-11-19-today-no-tag-no-ai-mark.md`).
  - #150–#152: calendar links cached 1 minute (was 15) and refreshed by the app every minute (was 10); sky cached 5 minutes (was 15); pull down above the horizon refreshes events and sky, pull down on the sea or titles refreshes headlines, each with its own spinner.
  - #153, #155: `GET /v1/google/calendars` and `POST /v1/google/events` (header `X-Google-Token`, never stored or logged), reviewed and passed, with the reviewer's follow-ups applied.
  - The plan `plans/2026-11-19-google-calendar-push.md` (approved by the user) and `memory/decisions/2026-11-19-google-calendar-api-and-refresh.md`.
  - The project now uses the real identity: bundle ID `technology.artisan.seasign`, team `Q79NR2FCR9` (`app-identity.xcconfig`, `api/wrangler.jsonc`).
- In flight:
  - #154 (`todo`, 5 of 7 criteria, code committed): Google sign-in in the app, calendar choice in Settings, Google events on Today, 5-second polling. A reviewer asked for changes; the seven fixes are listed in the task's last lead note (the main one: a cancelled request is treated as a Google failure). The user has not yet tried the real sign-in.
  - #156 (`review`, code committed, not yet reviewed): `POST /v1/google/watch`, `/unwatch`, the webhook `/v1/google/notify`, the D1 table `calendar_channels` (local migration applied) and the APNs sender. Tested with mocks only.
  - #20: still waiting for provider keys.
- Next:
  1. Ask the user how the Google sign-in went on the iPhone 16 Pro Max simulator (Settings → Connect Google Calendar); fix what it shows.
  2. Give #154 to an implementer for the review fixes, then re-review and close.
  3. Give #156 to a reviewer.
  4. Plan task D, the deploy to `api.seasign.app`: remote D1 and KV, the migration, the custom domain, the three APNs secrets typed by the user (`APNS_KEY`, `APNS_KEY_ID`, `APNS_TEAM_ID`), the app's base URL per build configuration. Ask before each step. First check after deploy: a tokenless POST from the Worker to APNs must answer 403 `MissingProviderToken`; if a Worker cannot reach APNs (HTTP/2), a relay is needed and that is a new service to ask about.
  5. Plan task E: Push Notifications capability, device-token registration, background push handling, channel upkeep; then task F, the end-to-end check with the user.
- Notes:
  - Nothing is deployed and no secret is set. Nothing has run against live Google or APNs. The user holds the APNs key file; the agent must never see it. The key ID and Google iOS client ID are in the plan (not secrets).
  - A `wrangler dev` started this session on port 8787 may still be running; the app in the Simulator needs it. The XcodeBuildMCP defaults point at the iPhone 16 Pro Max with the new bundle ID.
  - The new bundle ID installed as a new app; the old `com.example.seasign` app (with the user's pasted calendar link) is still on the Pro Max and the iPhone 16 simulators.
  - The iPhone 16 simulator holds the user's real zip and a personal calendar link: do not screenshot or log its calendar contents or change its settings.
  - Closed by the lead without a separate reviewer: #145–#152 except where a reviewer is named in the task log (#146 had one). #151 is done with one criterion unticked: no headline pull has been seen fetching real headlines, because the Pro Max follows no sites.
  - Not verified by anyone: VoiceOver on Today (description, the two refresh actions); pulls and taps on iOS 27.2; the Settings button after the pull gesture was added; real weather on screen for all twelve v11 states.
  - Open for the user: spinner colour (system grey) and its overlap with a full-width first event or headline; whether a headline pull should bypass the 30-minute site cache; whether working-location, focus-time, out-of-office and birthday entries should show; removing the AI mark from History, Saved and Reading too; duplicate events when one Google calendar is both connected and pasted; day-name size cap, daytime stars in bad weather, lighter mono type, and unused code from the old Today design.
  - Google test mode: at most 100 users, an "unverified app" warning, sign-in expires every 7 days; verification is needed before the App Store.
  - Background pushes are low priority and throttled by iOS; the app must keep fetching on return to the foreground. Coalescing pushes per device may be needed.
  - Still to correct: the `npx -y npm@11 install` row in the `AGENTS.md` CLI table.

## 2026-11-22 — Google sign-in, push and write access finished in code; day timeline; adding events by typing and by voice; nothing deployed

- Done:
  - #154, #156, #158, #159: Google sign-in review fixes, watch channels and APNs sender, and the app's push handling (`GoogleWatchKeeper.swift`, `RemotePush.swift`). The user tried the real Google sign-in on the iPhone 16 Pro Max simulator and it works. Push has never run for real (it needs the deploy).
  - #160, #162: pasted calendar links are checked every 5 minutes (was 1).
  - #161, #163, #165: no stars while the sun is up, stars spread evenly, horizon times the size of the event times.
  - #166–#172, #176: plan `plans/2026-11-22-day-calendar-and-voice.md`. API: a `day` parameter on both event routes, `accessRole` on the calendar list, `POST /v1/google/events/create`. App: the write scope `calendar.events.owned` and "Connect again to add events"; the day screen opened by tapping the events box on Today; adding an event by typing one line (`EventPhraseParser.swift`, `AddEventModel.swift`); adding by voice (`ios/Seasign/Voice/`) with read-aloud, a spoken Confirm or Cancel, and a Voice section in Settings.
  - #175: Connect again as a different Google account is a Disconnect then a fresh Connect; the same account's token is never revoked; connection and scopes in one save.
  - #177: the speech-recognition prompt wording the user chose. #179: a recognizer failure no longer says "Nothing was heard".
  - #181: the day screen is a full-day timeline, no scrolling (`DayTimeline.swift`, `DayTimelineView.swift`).
  - The user typed an event with + on the Pro Max simulator and it was created in their Google Calendar: the first real create.
  - Last verified by the lead at `2fe6ea3`: iOS suite 755 tests passed on iPhone 16 / iOS 18.3.1 and iPhone 17 / iOS 27.2. API last run at `d31f8dc`: `npm test` 1,978 passed, `tsc` clean; no API change since.
- In flight: nothing is in progress. The board has no claimed task.
- Next:
  1. Ask the user which features come next; they said more features come before the deploy and before checks on their phone.
  2. Ask whether the mic and + should go back to the top right with + under the mic (they are in the day screen's header row now; the user's first wording was stacked).
  3. Ask the user to tap the mic once on the Pro Max simulator and say which message shows: "Speech can't be recognised on this iPhone right now…" means #179 works there; "Nothing was heard" means the path where the error comes more than 2 s after the audio ends needs a task.
  4. Backlog in rough order of value: #178 (Google account-switch edge cases; a renamed Google email is taken for another account and ends the new sign-in), #164, #174, #173 (Pocket-TTS voice clone trial; the user allowed the install on this Mac, the cloning waits; read the licence first), #180 (voice checks on the user's iPhone).
- Notes:
  - Decisions: `memory/decisions/2026-11-22-day-calendar-voice-and-google-write.md` (voice in the product, the first permission prompts, Google write access, the scope is marked sensitive by Google) and `memory/decisions/2026-11-22-refresh-stars-deploy-and-checks.md`. Architecture notes for the day screen, voice and Connect again are in `memory/architecture.md`.
  - Nothing is deployed and no secret is set. #157 (deploy) is on hold by the user's choice; they have Cloudflare Free. #20 still waits for provider keys.
  - Not verified by anyone: live speech recognition, the read-aloud voice by ear, a spoken confirm, the two permission prompts on a phone (the Simulator cannot recognise speech on the device: error 1101 every time, the Mac's microphone does reach it); the three-scope consent screen was passed by the user but not described; VoiceOver on the day timeline and the events button; a real push; live polling.
  - Closed by the lead without a separate reviewer: #161, #163, #165, #166, #177, #179, #181, and the last parser pass and retry fix of #172 (`267626c`, `65c241c`). The voice code of #172 had two reviews.
  - Accepted by the user as built: "at ten to seven" is 6:50 PM; "next friday" is the first Friday after today; "12am"/"12:30am" with a day is the start of that day, "midnight" and "12 tonight" the end.
  - Simulators: the old `com.example.seasign` app was removed from every simulator at the user's request (with it the pasted calendar link on the Pro Max). The iPhone 16 Pro Max holds the user's real Google connection and has the build of `2fe6ea3`; do not screenshot or log it. Speech recognition is denied for the app on the iPhone 17 simulator (`simctl privacy reset` was refused), so the real listener cannot be driven there.
  - iOS test runs: one `xcodebuild` at a time, own `-derivedDataPath`, wait on `pgrep -x xcodebuild` (`pgrep -f` matches the waiting shell itself). A result counts only with `Test run with N tests ... passed` and `** TEST SUCCEEDED **`. The lead re-runs the suite before closing; an implementer's first report this session gave false pass counts. A lead run started while an implementer has uncommitted files compiles those files.
  - A `wrangler dev` started this session on port 8787 may still be running; the app in the Simulator needs it.
  - The app built for the iPhone 17 destination crashed at launch on the iPhone SE simulator (dyld, library not read); the iPhone 16 build ran there. Not looked into.
  - Still to correct: the `npx -y npm@11 install` row in the `AGENTS.md` CLI table.

## 2026-11-22 (later) — design round v12-imago started

- Done: #182: `design-ideas/v12-imago/` (look only, nothing in `ios/` or `api/`): v11's scene with the buttons and text redrawn after the user's reference `design-ideas/v12-imago/nasa.png`; `index.html`, twelve stills, `README.md` with every choice made without being asked; the v0 landing page and `design-ideas/README.md` list it. The lead viewed stills 01, 02, 03 and 08.
- In flight: nothing claimed. The user has been shown the first round and has not yet answered.
- Next: the user's reactions to v12 (accent colour: the reference's orange-red or v11's per-screen ink with `&ink=v11`; the four top tiles; events as leader rows; the fading titles; the bottom tiles Day, Do & get, Saved, History; the rim line), then iterate in `design-ideas/v12-imago/`. Nothing from v12 goes into the app until the user picks it.
- Notes: the user also asked how much a shipped voice clone would add to the app: roughly 120–160 MB by the published sizes of community Pocket-TTS ports (not measured; #173 would measure it). `memory/notes/2026-11-16-design-ideas.md` has the v12 row.

## 2026-11-22 (end of session) — v12-imago: bottom tile reads List

- Done: #183: in `design-ideas/v12-imago/` the second bottom tile reads `List` (was `Do & get`), at the user's request; `index.html`, `README.md` and the twelve stills updated (stills rendered with headless Chrome, 393×852 at 3×, `?state=<id>&bare&still`).
- In flight: nothing. No task is claimed and the working tree is clean.
- Next: the user's further reactions to v12 (only the List label has been asked for so far); then the items under "Next" in the two entries above.
- Notes: the v0 landing page thumbnails for v12 still show the first round. The user said "good" about v12 without choosing it for the app; nothing from v12 is built in `ios/`.

## 2026-11-23 — v12-imago finished as a mockup and built in the app: Today, four tabs, HUD color, restyled pages

- Done, design (`design-ideas/v12-imago/`): #184–#188 the top-left mark redrawn after the user's `logo-upper-left.png` (thin lines, two rounded corners, same height and line as settings); #189 the whole layout rebuilt after the user's own `mockup-1.png`; #190 the titles' plate runs rim to rim with a fading top.
- Done, app (plan `plans/2026-11-23-v12-in-the-app.md`, decisions `memory/decisions/2026-11-23-v12-replaces-v11.md`, wiring in `memory/architecture.md` under "v12 design in the app"):
  - #192 accent as one environment value, hue-to-color rule, `Settings.hudHue`, mono type tokens.
  - #193 Today as the mockup (events row formatter, star drag, tile bar).
  - #194 four tabs (Today, List, Saved, Listen placeholder); History opens from Saved.
  - #195 hue slider in Settings; Settings restyled. #196 day calendar and add-event sheet restyled. #197 read view, Do / Get, Saved, History restyled; notes in mixed case; warnings white with "!".
  - #199 14 points more room under the status bar on Today. #200 CLEAR CHECKED on each Do / Get list. #201, #202 Settings wording as the user wrote it ("Color", SEA SIGNS, OTHER CALENDARS, WEB PAGE ADDRESS).
- In flight: nothing claimed by the lead. #203 (adding the x-api MCP server to `.mcp.json`) is the user's own task, in `review` under owner `li`; the lead did not touch it.
- Next:
  1. The user's two open choices: dark yellows and greens on the hue slider; the now line behind a filled event on the day screen.
  2. #198: the v12 follow-ups (star drag by hand on both runtimes, History chip touch area, states nobody has seen on screen, large text sizes, iOS 18 look).
  3. #204 only if the user decides to build X handles (the X API is paid; findings and open questions are on the task).
  4. Older items still stand: #157 deploy on hold, #180 voice checks on the user's iPhone, #178, #164, #174, #173, #20.
- Notes:
  - Last verified by the lead at `3d71071`: iOS suite 830 tests passed on iPhone 16 / iOS 18.3.1 and iPhone 17 / iOS 27.2. No API change this session (API last verified at `d31f8dc`, 1,978 tests).
  - Not verified by anyone: the star drag by hand; VoiceOver by ear; large Dynamic Type; most restyled screens on iOS 18 (tests only); several rare states in the new style (listed on #198); the day screen after ended events went to 70%; the three labels of #202 on screen.
  - The iPhone 17 simulator has the latest build and five sample Do / Get items typed by an implementer. The iPhone 16 Pro Max simulator (the user's Google connection) still has the pre-v12 build.
  - `design-ideas/v12-imago/speach-icon.png` is the user's, untracked. The `fonts/` folder (Nulshock) is no longer in the repository folder; the lead did not remove it. The x-api MCP server was not loaded in this session; a new session should have it.
  - The mockup's page in `design-ideas/v12-imago/` does not have the 14-point top padding or the later wording; the app is ahead of it.

## 2026-11-24 — tester feedback on Today's text; HUD color picker with lightness

- Done:
  - #205 (tester feedback): Today shows the next 3 events (was 4) at 13 points; feed titles at 12 points. The iPhone SE now shows one title; with no zip the events box says "Set zip code in Settings" where the full sentence does not fit.
  - #206: the hue slider in Settings is replaced by a color block: hue left to right, the existing colors along the bottom fading to white at the top (`Settings.hudLightness`, measured in CIE L*; old-schema test `Task205Schema`; DEBUG `-debugLightness`). The old 3:1 ceiling against the white date tile is lifted at the user's request; the two 4.5:1 floors hold over the whole block. Details in `memory/architecture.md` ("v12 design in the app") and `memory/decisions/2026-11-23-v12-replaces-v11.md`.
- In flight: nothing claimed by the lead. #203 is the user's own task, in `review` under owner `li`.
- Next:
  1. The user's open choices: whether the iPhone SE should get its second title back (a tighter gap between titles); whether the block should need a short press so a scroll that starts on it does not change the color; dark yellows and greens along the block's bottom edge; the now line behind a filled event.
  2. #198: the v12 follow-ups, now including VoiceOver on the color block, the voice timing tests that fail under machine load, and two out-of-date test names.
  3. Older items still stand: #204 (X handles, on hold), #157 deploy on hold, #180, #178, #164, #174, #173, #20.
- Notes:
  - Last verified by the lead at `894d7f4`: iOS suite 840 tests passed on iPhone 17 / iOS 27.2 and, on a rerun, on iPhone 16 / iOS 18.3.1. The first iPhone 16 run failed two voice timing tests (`anythingButAWholeConfirmOrCancelDoesNothing`, `theAnswerWindowClosesAfterAFewSeconds`) while the machine's load average was near 77; neither task touched them. No API change.
  - The last fix on #206 (`fa8eb83`: the block's pan takes part only in touches that go down inside it; on iOS 18 the earlier version stopped slow swipes from scrolling anywhere in Settings) was checked by hand on both runtimes by the implementer and by the tests, not by a reviewer.
  - Not verified by anyone: VoiceOver's hue and lightness controls in the running app; large Dynamic Type; the short zip prompt on screen; the Pro Max layout of #205 on screen.
  - The iPhone 17 simulator has the latest build, on the default color. The iPhone 16 Pro Max simulator still has the pre-v12 build. `design-ideas/v12-imago/speach-icon.png` is the user's, untracked.

## 2026-11-24 (later) — open choices settled, app icon, subscription plan: phase A done on the phone, phase B started in the API

- Done:
  - The four open choices and the older open items: #207 (iPhone SE shows two titles), #208 (now line across a filled event), #209 (color block needs a short press), #210 (default color `eb4f28`), #211 (app icon, the user's v4 in `design-ideas/app-icon/`), #212 to #214, and #164, #174, #178, #198. Decisions in `memory/decisions/2026-11-24-four-open-choices.md`.
  - The subscription plan, approved by the user: `plans/2026-11-24-account-and-subscription.md`; decisions and the HARD RULE (no AI on a subscription that is not active, ever) in `memory/decisions/2026-11-24-subscription-gate-and-ai-lapse-rule.md`; StoreKit research and experiments in `memory/notes/2026-11-24-storekit-research.md`.
  - Phase A (phone), each task reviewed by someone other than its writer: #215 subscription state from StoreKit; #216 the AI rule (one send site, a fresh read before every search); #217 the gate on Settings (popup, purchase, restore, free zip code, read-only Settings when not Subscribed, Debug subscription state); #218 fresh-install content (Hacker News, Wired Science, Ars Technica Space; "Go outside" and "Concert tickets"; "Add your calendar... ↑").
  - Phase B (API) split into #13, #221 to #225. #13 done after two security reviews: Better Auth with Sign in with Apple by native ID token, bearer sessions, auth tables (migrations 0001, 0002). Decisions in `memory/decisions/2026-11-24-accounts-in-the-api.md`.
- In flight:
  - #221 is `blocked` on the user's choice of how the server verifies Apple's purchase data. Built and reviewed (`477be94`, `ee671ba`): the `entitlements` table (migration 0003), `isActive` / `activeEntitlement`, the `requireEntitlement` gate, and `recordVerifiedSubscription`, which nothing calls yet. Remaining work and the reviewer's design questions are in the task log.
  - #222 to #225 wait on #221. #14 (phase C on the phone) waits on phase B and on the user's approval of the Sign in with Apple and In-App Purchase capabilities.
- Next:
  1. The user's decisions, listed in the two decision records of this date: the popup, read-only and AI-toggle wording; HUD color locked for non-subscribers; removing the AI key when lapsed; Settings when the subscription can't be checked; starter site categories (Tech, Science, Space); the arrow's position; Apple verification (the lead recommends the App Store Server API with a key the user sets); whether sandbox purchases count in production; session length (7 days sliding now, 90 suggested); whether account deletion revokes Sign in with Apple access automatically; which simulator and which part of the screen looks darker than the web mockup.
  2. Once verification is chosen: finish #221, then #222 (sync), #223, #224, #225. #222 could start earlier against the existing gate if the user wants.
  3. Follow-up tasks: #220 (phone, from the #217 and #218 reviews), #226 (API accounts, from the #13 reviews), #219 (v12 polish). Unexplained and recorded on #220: the StoreKit purchase and restore tests failed on a brand-new iOS 27.2 simulator while passing on iPhone 17 and iPhone 16.
  4. Only the user can do: phase D of the plan (App Store Connect product `technology.artisan.seasign.monthly` at 2.99 a month, the terms page at `https://artisan.technology/seasign-terms`), setting `BETTER_AUTH_SECRET` (32 characters or more) for local dev and production, and the deploy (#157, now also needing migrations 0001 to 0003).
- Notes:
  - Last verified by the lead: iOS suite at `f1c9514`, 1025 tests in 110 suites passed on iPhone 17 / iOS 27.2 and iPhone 16 / iOS 18.3.1 (unanchored `✘ Test` grep: 0). API at `ee671ba`: `npm test` 24 files, 2114 tests passed; `npx tsc --noEmit` exit 0. The OpenAPI spec did not change in phase B so far.
  - Until the product exists in App Store Connect a real subscription read is Unknown. The iPhone 17 and iPhone 16 simulators have the persisted Debug subscription state `subscribed`, so Settings opens there; AI search on the user's own store stays off on Debug builds by design (the debug state never reaches AI search, a purchase or a restore).
  - Not verified by anyone: a real purchase sheet, Manage Subscription, a Live StoreKit read, a real expiry reaching a running app, VoiceOver on the locked color block and on the calendar prompt, real Apple identity tokens, deployed D1, CPU time per authenticated request on Workers.
  - The plan's phase B item 2 says the purchase carries the account's ID; the approved flow is purchase first, then sign-in, so the link is made after sign-in (recorded in the accounts decision file).
  - Reading test logs: Swift Testing starts parameterized result lines with a zero-width space, so grep `✘ Test` without `^`. One `xcodebuild` at a time, each with its own `-derivedDataPath`.
  - Commits by the #218, #13 and #221 implementers carry a `Claude Opus 5.5` co-author line (their harness reminder), not the project's Fable 5.2 line; history is not rewritten.
  - Left on this Mac by #218: simulators "T218 iPhone 17 Pro", "T218 Test", "T218 iPhone SE" and an XcodeBuildMCP profile `t218`. The iPhone 16 Pro Max simulator was not touched this session. `design-ideas/v12-imago/speach-icon.png` is the user's, untracked. #203 is the user's own task, in `review`.

## 2026-11-27 — all open decisions answered; two price tiers and AI on Seasign's own key; accounts, subscription check, sync and account deletion built in the API and on the phone

- Done:
  - The user answered every open decision of 2026-11-24 and those the answers raised: `memory/decisions/2026-11-27-user-decisions.md` (also holds the lead's calls made while the user was away). New plan: `plans/2026-11-27-two-tiers-and-own-ai-key.md` (2.99 a month without AI search, `technology.artisan.seasign.monthly`; 5.99 with it, `technology.artisan.seasign.ai.monthly`; AI search on the Worker secret `ANTHROPIC_API_KEY`, one search per account per UTC day; the user's-own-key screen and the OpenAI, Gemini and Perplexity adapters are deleted). The HARD RULE (no AI on a lapsed subscription) is now enforced by the server.
  - API, each task reviewed by someone other than its writer, most after rework: #221 (entitlements, tiers), #226 (accounts follow-ups, 90-day sessions), #227 (`POST /v1/subscription/link`, App Store Server API, `appAccountToken`), #228 (App Store Server Notifications as a signal), #224 (`POST /v1/discover` behind session + active 5.99 entitlement + daily limit), #222 and #233 (`/v1/sync/*`), #223 and #234 (`DELETE /v1/account`, Sign in with Apple revoke), #225 (morning refresh Cron Trigger, never AI), #236. Migrations 0001 to 0008.
  - Phone: #229 (two tiers in the popup and Settings), #220, #230 (AI section on the server's key, spec and client regenerated), #14 (Sign in with Apple after purchase, account section, deletion), #238, #239, #237 (sync; five rounds of review, see Notes). Docs #231. #20 cancelled.
- In flight: nothing claimed. #203 is the user's own task, in `review`.
- Next:
  1. Only the user can do: the App Store Connect subscription group with both products; the In-App Purchase key, key ID and issuer ID; the Sign in with Apple key, key ID and team ID, and Sign in with Apple enabled on the App ID; `ANTHROPIC_API_KEY` with a monthly spend limit in the Anthropic Console; `BETTER_AUTH_SECRET`; `SYNC_ENCRYPTION_KEY`; the terms-page sentence about Anthropic; a re-read of Apple's guideline on third-party AI; the Workers Paid plan question (the Free plan's 10 ms CPU cap is unverified against the feed route and the morning refresh); the deploy (#157, migrations 0001 to 0008). Placeholders for every secret are in the API's example environment file.
  2. The user's open decisions: #232 (Apple consent-revoked notices); whether AI mode and interests sync; the sync limits (10 calendar links, 50 sites, 500 list items, 1000 saved items); whether a second account signing in on a phone with data receives that phone's rows (as built: yes, merged); the Alaska/Hawaii refresh window and the 30-minute feed cache (#235); whether a failed search always uses up the day (as built: given back at most twice); whether the Lapsed note mentions the HUD color.
  3. Wording awaiting the user's approval: #229 ("AI search is part of the plan with AI search.", "Renews monthly until you cancel."); the AI section strings of #230 (`ios/Seasign/AISearch/`); the account strings of #14 (`ios/Seasign/Account/`); the server message of #234 and the sign-out line of #239; from #237 `SyncWords.limitNote`, `SyncWords.tooLong`, `FeedModel.notInUseNote`, `EventsModel.notInUseNote`, "Notes are full", "1 character left".
  4. Follow-up tasks: #241 (sync: remove rows by absence only on a server signal; until then do NOT restore the D1 database to an earlier point while phones sync, noted on #157), #242 (merged saved-article notes repeat), #240 (small phone follow-ups), #235 (morning refresh follow-ups), #219.
- Notes:
  - Last verified by the lead at `1db8775` (code of `f75ab83`): API `npm test` 29 files, 2437 tests passed, `npx tsc --noEmit` exit 0; iOS 1313 tests in 139 suites passed on iPhone 17 / iOS 27.2 and iPhone 16 / iOS 18.3.1, `** TEST SUCCEEDED **`, unanchored `✘ Test` grep 0.
  - #237 failed four reviews on data loss before passing the fifth; each reviewer wrote new failing tests (probe files are in the session scratchpad and may be gone; their cases are in `SyncReworkTests`, `SyncRound3Tests`, `SyncRound4Tests`, `SyncRound5Tests`). One blocker (round 4) came from the lead's own too-wide ruling. The rulings are in the task 237 log and the decisions file; `memory/architecture.md` has the structure with a "changed by rounds 3 to 5" addendum. For any future change to sync: have a reviewer attack it with their own tests.
  - Sync cannot run on any real phone yet: it needs Subscribed with a session, and a real subscription read is Unknown until the products exist.
  - Not verified anywhere: real answers and notifications from Apple, whether an upgrade keeps the original transaction ID and token, the real Sign in with Apple sheet and revocation, deployed D1, KV and cron, the real cost of a search (estimated $0.03 to $0.04, not measured), sync between two real phones, a real push, a D1 restore.
  - Process lessons: commit the board by path after `git add tasks` (a plain `git commit` once swallowed an implementer's staged deletions; `git commit -- tasks` alone skips untracked task files); reviewers work in a `git archive` export with a unique folder name and a fresh `npm ci`; stub every fetch in probes (one reviewer probe may have reached api.anthropic.com with a fake key); one `xcodebuild` at a time.
  - Some subagent commits carry a `Claude Opus 5.5` co-author line; history is not rewritten. `design-ideas/v12-imago/speach-icon.png` is the user's, untracked. The iPhone 16 Pro Max simulator was not touched; the iPhone 17 simulator's store got the sync migration once (1 site, 4 list items, no marks; checked from a read-only copy).

## 2026-11-30 — open decisions and wording settled, sync hardened against a restore, AI settings sync, Listen built (YouTube channels, playlists, podcasts)

- Done (each task reviewed by someone other than its writer; small ones by the lead reading the diff):
  - The user's answers of the day: `memory/decisions/2026-11-30-user-decisions.md` (the nine open decisions, all wording approved, the Listen answers, iPhone-17-only testing for this session). The user said to finish features before deploying.
  - API: #232 (Apple's consent-revoked and account-deleted notices end that person's sessions; `POST /v1/apple/sign-in-notifications`) and #248; #243 (any AI search that reached Anthropic uses up the day, no give-back: at most 1 call per account per UTC day); #244 (AI mode and interests as sync settings, interests encrypted at rest); #235 (morning refresh slots, https-only sites in sync, one shared hidden-character rule that allows the direction marks in sync text); #241 API side (a database-wide sync epoch, reset reasons, the stored time in push answers; migration 0009); #249 and #251 (Listen: `POST /v1/listen/resolve`, `POST /v1/listen/feed`, `/v1/sync/listen-links`; migration 0010).
  - Phone: #245, #246 (wording; a failed search is not retried the same day); #247 (AI mode and interests sync; spec and client regenerated); #240 (notes editor at the cap, stored refusal day capped); #242 (merged saved-article notes no longer repeat, after one rework); #241 phone side (rows are removed by absence only on the server's `tombstones_dropped`; the mark takes the server's stored time; two rounds); #250 (Listen screen, Listen section in Settings, podcast player with background audio; live-checked against the three real starter links on the T218 Test simulator); #252 (Listen links sync; voice and podcast audio share one queue off the main thread; Today's minute loop stops in the background); #254 (the line "Turn on Let AI Search on this iPhone to use it here.").
  - Plan `plans/2026-11-30-listen.md`; restore runbook `memory/notes/sync-restore-runbook.md`; `AGENTS.md` STACK has Listen and the audio background mode.
- In flight: nothing claimed. #203 is the user's own task, in `review`.
- Next:
  1. Whatever features the user adds next; then the deploy.
  2. #253: small follow-ups from the day's reviews, the full iOS run on iPhone 16 / iOS 18.3.1 (skipped today at the user's instruction; `NotesEditorTests` and the Listen player's iOS 18 interruption branch matter most), and the checks only a real iPhone can make (a podcast with the screen locked and the lock-screen controls, a call, headphones, the YouTube and YouTube Music apps opening, adding an event by voice after the audio-session change, the keyboard over Add link).
  3. Only the user can do, unchanged from 2026-11-27 plus: at Apple, set the Sign in with Apple server-to-server endpoint to `/v1/apple/sign-in-notifications`; the terms page must also say interests are stored by Seasign. Deploy (#157): migrations 0001 to 0010, 0009 applied before the Worker is deployed; the Workers plan question now also covers Listen (20 channels can mean more outbound requests in one call than the Free plan allows).
  4. #219 (polish, waits), #173 and #180 (voice trials, skipped for now), #204 (X handles, not now).
- Notes:
  - Last verified by the lead: API at `7391459` (unchanged since in `api/` and `openapi/`): `npm test` 36 files, 2580 tests passed, `npx tsc --noEmit` exit 0. iOS at `5af6a7c`: 1490 tests in 153 suites passed on iPhone 17 / iOS 27.2, `** TEST SUCCEEDED **`, unanchored `✘ Test` grep 0. iOS 18.3.1 was not run for anything after `1db8775`.
  - Flaky under load, pass alone: `rate-limit.test.ts` "refuses past the limit" (30 s timeout) and a StoreKit refund test on the iPhone 17 simulator.
  - Sync still cannot run on a real phone (no products in App Store Connect). Known limits kept on purpose: a removal can come back after a server restore to before it or on a fresh install after the 90-day tombstone drop; the echo rule's residual with identical text; a restore without the runbook's epoch step. After any D1 restore follow the runbook; its open item (clearing `entitlements.confirmed_at` so AI cannot run for an hour on a subscription that ended after the restore point) was skipped by the user for now.
  - Listen: YouTube and YouTube Music audio is never played in the app (stated to the user from the lead's memory of YouTube's terms, not re-read); a channel's regular-videos list uses an undocumented `UULF` playlist with a fallback; how YouTube answers requests from Cloudflare's network is unknown until the deploy. Starter rows go to fresh installs only.
  - Process: one development test run sent a real GET to YouTube's public feed (a stub installed before sign-in, which restores the real fetch); install fetch stubs after sign-in helpers. Several agents overlapped `xcodebuild` runs; wait for `pgrep -x xcodebuild` to be empty before building, do not chain the check and the build. `git commit` naming the status file is blocked by a hook; the wrap-up commits used `git add -u`.
  - Some subagent commits carry a `Claude Opus 5.5` co-author line; history is not rewritten. `design-ideas/v12-imago/speach-icon.png` is the user's, untracked. The iPhone 16 Pro Max simulator was not touched; on the iPhone 17 simulator only unit tests ran. One read-only LLDB attach and one UI-inspection call reached simulators other than T218 Test by mistake (an iPhone SE test simulator, and one unidentified); nothing was changed there. XcodeBuildMCP's active profile is `t254` (T218 Test).

## 2026-12-01 — the app is free: subscriptions removed, AI search on the person's own key (Anthropic or OpenAI), an account before changing settings

- Done (each task passed an independent reviewer's own test run):
  - The user's decisions: `memory/decisions/2026-12-01-free-app-own-ai-key.md`; plan `plans/2026-12-01-free-app-own-ai-key.md`. No subscriptions at all; accounts and sync free; AI search on the person's own key, Anthropic or OpenAI only; **the hard rule is now "Seasign never pays for AI"** (no server AI key; replaces "no AI on a lapsed subscription"); an account is required before changing settings, offered on first open with "Not now", the zip code free; signed out: data stays, Settings locks, AI stops.
  - API: #255 (`POST /v1/discover` takes the key in `X-LLM-Key` and `provider` in the body, no session, no D1 or KV; guard tests `api/test/no-server-ai-key.test.ts` and the environment Proxy in `api/test/discover.test.ts`); #256 (App Store check, link route, notification handler, entitlement check deleted; sync needs only a session; the morning refresh covers every account's sites; tables and migrations untouched).
  - Phone: #257 (StoreKit, the paywall and subscription state deleted); #258 (spec and client regenerated; provider choice, key in the Keychain per provider, cap 1 to 20 a day, one-time confirmation per provider; a search needs session + provider + key + confirmation); #260 (`ios/Seasign/Account/AccountPrompt.swift`: first-open prompt, `SettingsCover` is the only way to build Settings).
  - Lead's fix inside #258: the `bearerAuth` security scheme is registered in `api/src/routes/sync.ts` (it was lost with the subscription routes and the Swift generator refused the spec); `api/test/spec-security.test.ts` pins it.
  - `AGENTS.md` STACK, `BUILD.md` and the top of `memory/architecture.md` describe the new design.
- In flight: nothing claimed. #203 is the user's own task, in `review`.
- Next:
  1. Waiting for the user: approval of the five new strings of #260 ("Create your Seasign account.", "Your account keeps your settings, calendars, sites and lists on all your devices.", "You can create it later from Settings.", "Your sign-in can't be read on this iPhone right now.", "If it has just restarted, unlock it and try again."); whether list, saved-article and event changes outside Settings also need an account (built: they do not); whether API keys are removed from the phone on account deletion (built: sign-out and deletion leave them).
  2. #259: bounds for free accounts before the deploy (storage per account, no per-account write limit, refused site addresses padding the morning refresh).
  3. #253: the low findings of the #260 review, the iOS 18.3.1 run (not run on 2026-11-30 or 2026-12-01, at the user's instruction), the real-iPhone checks. These now need a working sign-in, so the deploy or a Debug account sample.
  4. #157 deploy: see its note of 2026-12-01. No In-App Purchase key or App Store notification address; no AI key on the Worker; settle whether Cloudflare's invocation logs record `X-LLM-Key` (else set `observability.logs.invocation_logs` to false).
- Notes:
  - Verification at HEAD: API by the lead at `37a5861` (`api/` unchanged since): 36 files, 2311 tests passed, `npx tsc --noEmit` exit 0. iOS by the #260 reviewer on an export of `50084a9` (`ios/` unchanged since): 1368 tests in 154 suites passed on iPhone 17 / iOS 27.2, `** TEST SUCCEEDED **`, 0 `✘ Test` lines. The lead did not run the iOS suite itself.
  - Never verified: a real search with a real key (the OpenAI adapter, model `gpt-6-luna`, matches OpenAI's documentation only); saving a key on screen (typing into the secure field did not register in the simulator); a real Sign in with Apple.
  - Session unknown (Keychain unreadable): the task said "nothing opens"; the build shows a prompt with a note, Try again, Change zip code and Not now. Told to the user.
  - The approved line "Your account keeps your settings on all your devices." now shows nowhere (its branch in the Account section is unreachable); the longer new line replaces it.
  - Lesson: a task that deletes a route file must check the generated spec still builds a client; no API test caught the lost security scheme until the lead added one.
  - Debug: `-debugOpenSettings` now needs `-debugAccount signedIn`; `-debugAccountPrompt YES` shows the first-open prompt. On T218 Test the prompt flag is set (`-accountPromptDone NO` shows it again). Most subagent commits carry a `Claude Opus 5.5` co-author line; history is not rewritten.

## 2026-12-01 (later) — the user's first sign-in test: the local server needed an auth secret

- Done: no code changed. The user tried the sign-up flow; after the Apple password no account was created, because no server was running (Debug builds call `http://localhost:8787`, `ios/Seasign/API/SeasignAPI.swift`; nothing is deployed, #157). The lead applied the local D1 migrations (0009 and 0010 were pending) and started `npx wrangler dev --port 8787` in `api/`. Sign-in first answered 503 `auth_unavailable`; the user then set `BETTER_AUTH_SECRET` in the local secrets file themselves; after a restart a dummy token is answered 401 `INVALID_TOKEN`, so accounts are on locally.
- In flight: nothing claimed. The user had not yet reported the result of a retry with a real Sign in with Apple when the session ended.
- Next:
  1. Ask the user how the retry went. A real Apple token has never gone through the server. If it fails, read the `wrangler dev` output. Untested suspect: `BETTER_AUTH_URL` in `api/wrangler.jsonc` names `https://api.seasign.app` while the local server is `http://localhost:8787`.
  2. The local server stops with the session: start it again with `npx wrangler dev --port 8787` in `api/` (a change to the local secrets file needs a restart; it was not picked up live).
  3. The open items of the entry above are unchanged: the five strings of #260 and the two questions for the user, then #259, #253, #157.
- Notes: the lead did not see which message the app showed the user after the failed sign-in, nor which device they used. If the app showed no message at all, that is a bug to file.

## 2026-12-02 — first real Sign in with Apple works locally; arXiv listings, 2000-character excerpts, pinned close mark

- Done (each closed after an independent reviewer's pass):
  - The user signed in with a real Apple account in the iPhone 17 simulator against local `wrangler dev`, and sync ran. What it took is in `memory/notes/2026-12-02-local-sign-in-testing.md`: the App ID lacked the capability (the user fixed it), Apple's key server refuses the local runtime's `Cf-Worker` header (start with `npx wrangler dev --port 8787 --host api.seasign.app`), and #262: Simulator builds treat Apple's "revoked" credential answer as unknown (`ios/Seasign/Account/AppleSignIn.swift`).
  - #263: `POST /v1/sites/resolve` follows an `arxiv.org/list/<category>/...` page through `https://rss.arxiv.org/rss/<category>` (`arxivFeedFor` in `api/src/routes/sites.ts`).
  - #264: excerpts up to 2000 characters (API feed 300 → 2000, phone 600 → 2000, sync 1200 → 4000 UTF-16 units; spec and client regenerated). AI search's 300 is unchanged.
  - #265: the reading screen's close mark stays in a band above the scrolling page, with an escape accessibility action; a sync test that fails if the phone's excerpt cap goes back to 1200.
  - Decisions: `memory/decisions/2026-12-02-excerpts-arxiv-and-close-mark.md`. The user dropped the idea of a paid download without accounts.
- In flight: nothing claimed. #203 is the user's own task, in `review`.
- Next:
  1. Offer the user the current build on the iPhone 17 simulator: it has the #264 build installed (by the lead, at the user's request), not #265's pinned close mark. Ask before installing; never screenshot or drive the app there.
  2. Still waiting for the user from 2026-12-01: the five strings of #260, whether changes outside Settings need an account, whether API keys are removed on account deletion. New: whether History and the Settings-style pages also pin their close mark.
  3. #261: 4217 `POST /v1/google/events` calls in about a day in the local server log from the iPhone 17 app; not investigated (the lead's guess: a per-minute poll per calendar).
  4. #259, #253 (now also holds the low findings of the #263, #264 and #265 reviews), #157 (its note of 2026-12-02: check a real sign-in first after the deploy).
- Notes:
  - Verification at HEAD: API by the #264 reviewer on an export of `bf9df1d` (`api/` unchanged since): 36 files, 2317 tests passed, `npx tsc --noEmit` exit 0. iOS by the #265 reviewer on an export of `1a2a48b` (`ios/` unchanged since): 1371 tests in 154 suites passed on T218 Test / iOS 27.2, `** TEST SUCCEEDED **`. Not run on iOS 18.3.1.
  - Never verified: VoiceOver's scrub closing the reading screen; the reading screen opened from History and Saved; a real AI search with a real key; saving a key on screen.
  - Unexplained: the add-event popup "closing" for the user on iPhone 17 was the app being sent to the home screen by the simulator (the process never died); the same build worked on T218 Test. The lead's guess is the Mac keyboard; the user chose to skip it. Details at the end of the note file above.
  - The local server (`wrangler dev`, port 8787) and its local D1 hold the user's test account; the server stops when the session ends. The auth secret is in the local secrets file, set by the user.
  - During this session the lead patched two files of the installed auth library under `api/node_modules` with a log line to find the refusal reason, and restored both from backups (0 matches for the marker afterwards).
