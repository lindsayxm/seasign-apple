---
id: 249
title: API: Listen — resolve and feed routes for YouTube channels, YouTube playlists and podcast feeds; sync collection for listen links
status: review
owner: implementer-1
depends_on: []
created: 2026-12-01T01:00:40Z
updated: 2026-12-01T01:28:00Z
---

## Goal

Plan: plans/2026-11-30-listen.md (read it in full; it holds what was checked against YouTube on 2026-11-30). Build items 1 to 4 of the plan in api/: POST /v1/listen/resolve, POST /v1/listen/feed, the fifth sync collection /v1/sync/listen-links (limit 20, UUIDv5 IDs from the canonical form, tombstones, the task 241 epoch contract, account deletion removes the rows), additive migration after 0009. Model the routes on the followed-sites routes (resolve and feed), their KV cache, rate limits and tests. YouTube requests go only to fixed YouTube hosts built by the server from a validated channel ID, handle or playlist ID (never fetch a URL as pasted); a podcast feed URL is user-supplied and goes through the one outbound helper. The channel page is about 1.4 MB: read it as a stream and stop at the channel ID, with a cap that fits; do not raise the cap for user-supplied URLs. Regular videos only: try the UULF list, fall back to the channel feed, and say which was used in the answer. Podcast: newest episode by publication time, https audio enclosure only (an http enclosure is left out with a flag), title cleaned with the existing text rules. Text from YouTube and from feeds is third-party text: clean it as feed titles are cleaned. Regenerate openapi/openapi.json at the end (api/ is free of other implementers now).

## Acceptance criteria

- [ ] Tests with stubbed fetches: each link form resolves; the two examples from the plan produce 'lindsay.making - hum@n_3l3m3nts' and 'The Diary Of A CEO - <newest regular video>'; a podcast feed gives the newest episode with its audio URL; private hosts, non-https and oversize answers refused; the sync collection (limit, IDs, tombstones, epoch, account deletion)
- [ ] npm test and npx tsc --noEmit pass; spec regenerated

## Relevant files

- api/src/routes
- api/src/lib
- api/src/db/schema.ts

## What's been tried

- First version of the resolve-to-sync round-trip test installed the fetch stub before account(); signInAs restores fetch with mockRestore, which removed the stub, so that one development run sent a real GET to https://www.youtube.com/feeds/videos.xml?playlist_id=PLSGWp60h5B1Y (it answered and parsed: ok) and one to feeds.example.com (failed). Fixed by stubbing after sign-in, as sync-world.ts says. Install fetch stubs AFTER signInAs.

## Log

- 2026-12-01T01:00:40Z [li] created (todo)
- 2026-12-01T01:00:40Z [implementer-1] status: todo → in-progress — claimed by implementer-1
- 2026-12-01T01:24:12Z [implementer-1] Built in 283cedf. Routes: POST /v1/listen/resolve, POST /v1/listen/feed (open, no account; rate-limit groups resolve and feed shared with the site routes), GET/POST /v1/sync/listen-links (fifth collection in the COLLECTIONS loop). Migration 0010_listen_links (additive: table sync_listen_links + revision index + sync_state.listen_links_floor). Lead's mid-task addition done: podcast feeds read as a 512 KB prefix (new safeFetch option truncate), cut after the last complete </item>, newest by pubDate among items read; enclosure handed on as given when https/public host/audio. Decisions: opensIn (youtube|youtube_music) added for playlists, not part of ID/cache key; sync ID = UUIDv5 of bare canonical (as sites use url); opensIn is a checked nullable string in the spec, not a nullable enum (Swift generator). Spec regenerated: only Listen paths/schemas added, nothing else changed. iOS app built OK against the new spec (scratch DerivedData, nothing in ios/ written).
- 2026-12-01T01:24:12Z [implementer-1] SHAPES FOR THE PHONE (#250).
  (1) POST /v1/listen/resolve, body {"url": "<as pasted>"} -> 200 always for a readable body. Success: {"ok":true,"kind":"youtube_channel"|"youtube_playlist"|"podcast","canonical":"<string>","opensIn"?: "youtube"|"youtube_music" (playlists only),"name":"<string>","title"?:"<string>","url"?:"<https string>","published"?:"<ISO UTC, seconds, Z>","videos"?:"regular"|"all" (channel only),"audioUrl"?:"<https string>" (podcast),"audioLeftOut"?:bool (always present for podcast),"durationSeconds"?:int (podcast)}. Failure: {"ok":false,"error":"invalid_url"|"blocked_host"|"unsupported_link"|"not_found"|"fetch_failed"|"timeout"|"too_large"|"not_feed"}. 400 {"error":"invalid_request","message":"Send the link as url"}; 429 rate_limited with Retry-After 60; 500 internal_error. Store kind, canonical, opensIn (null when absent) and name.
  Examples: https://music.youtube.com/playlist?list=PLSGWp60h5B1Y -> {"ok":true,"kind":"youtube_playlist","canonical":"PLSGWp60h5B1Y","opensIn":"youtube_music","name":"lindsay.making","title":"hum@n_3l3m3nts","url":"https://music.youtube.com/playlist?list=PLSGWp60h5B1Y"}. https://www.youtube.com/@TheDiaryOfACEO/videos -> {"ok":true,"kind":"youtube_channel","canonical":"UC<22>","name":"The Diary Of A CEO","title":"<newest regular video>","url":"https://www.youtube.com/watch?v=<id>","published":"...Z","videos":"regular"}.
  (2) POST /v1/listen/feed, body {"links":[{"kind":..., "canonical":..., "opensIn"?: "youtube"|"youtube_music"|null}]} (1 to 20) -> 200 {"rows":[{"index":0,"ok":true, ...same row fields as resolve: name, title?, url?, published?, videos?, audioUrl?, audioLeftOut?, durationSeconds?} | {"index":1,"ok":false,"error":"<code above>"}]} in request order. 400 {"error":"invalid_request","message":"Send 1 to 20 links, each with kind and canonical"}. Row display: "name - title" (title absent: show name alone). Tap: open url (YouTube rows: the YouTube / YouTube Music app or browser); podcast with audioUrl: play it in the app; audioLeftOut true: no playable audio, open url. Cached 30 min per link server-side.
  (3) Sync /v1/sync/listen-links, same contract as the other collections (cursor, epoch, resetReason, tombstones, limit_reached; cap 20). Push row: {"id":"<UUIDv5 of canonical, namespace 30e52bf9-b327-4203-8d86-34699adc1d77>","updatedAt":ms,"kind":...,"canonical":...,"opensIn":"youtube"|"youtube_music"|null (only a playlist may set it; may be left out),"name":"<0-240 UTF-16 units>","createdAt":ms} or a deletion {"id","updatedAt","deleted":true}. Pull row: {"id","updatedAt","deleted","kind","canonical","opensIn","name","createdAt"} (all content null on a tombstone). Test vectors: UUIDv5("UCGq-a57w-aPwyi3pW7XLiHw")=886e0b76-2ebb-58b7-a620-fd96999fa6ce, UUIDv5("PLSGWp60h5B1Y")=a701ced6-ac55-5488-a4a4-88fa538f6002, UUIDv5("https://feeds.simplecast.com/4T39_jAj")=6d7e8960-539d-5068-89c2-c7e11bf52756. Push the name exactly as resolve answered it (it already passes the sync text rule). A kind/canonical mismatch or opensIn on a non-playlist is the fixed 400 for the whole push.
- 2026-12-01T01:24:12Z [implementer-1] Verification: npm test 36 files / 2574 tests pass (one run had a 30 s timeout in rate-limit.test.ts 'notify: refuses past the limit' under full-suite load; it passes alone and passed on the next full run; that test is not touched here). npx tsc --noEmit clean. New tests: test/listen.test.ts 38, test/sync-listen.test.ts 8; listen links added to PATHS/COLLECTIONS in sync.test.ts and sync-restore.test.ts and a seed row in account.test.ts. Every fetch stubbed.
- 2026-12-01T01:28:00Z [implementer-1] Follow-up 6e33dbe (from the advisor's check): POST /v1/listen/feed with kind podcast and a canonical on a YouTube host was fetched through safeFetch as given; now checkedLink refuses it as unsupported_link (5 rows added to the zero-fetch test). UULF attempt capped at half the link's time so the fallback still runs when it hangs. Full npm test after the fix: 36 files / 2574 pass; tsc clean; spec regenerated, no change.
- 2026-12-01T01:28:00Z [implementer-1] tried: First version of the resolve-to-sync round-trip test installed the fetch stub before account(); signInAs restores fetch with mockRestore, which removed the stub, so that one development run sent a real GET to https://www.youtube.com/feeds/videos.xml?playlist_id=PLSGWp60h5B1Y (it answered and parsed: ok) and one to feeds.example.com (failed). Fixed by stubbing after sign-in, as sync-world.ts says. Install fetch stubs AFTER signInAs.
- 2026-12-01T01:28:00Z [implementer-1] status: in-progress → review
