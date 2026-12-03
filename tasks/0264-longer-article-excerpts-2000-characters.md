---
id: 264
title: Longer article excerpts: 2000 characters from the feed, on the phone and in sync; the reading screen's excerpt scrolls
status: review
owner: implementer-1
depends_on: []
created: 2026-12-03T01:14:49Z
updated: 2026-12-03T01:36:21Z
---

## Goal

The user (2026-12-02) wants the article screen to show more than the first few sentences. Today: the API cuts a feed item's excerpt to 300 characters (MAX_EXCERPT in api/src/lib/feed-parse.ts); the phone keeps 600 (SiteText.excerptLimit in ios/Seasign/Feed/FeedRules.swift); sync accepts 1200 UTF-16 units (api/src/routes/sync.ts line 252, SyncRules.savedExcerpt in ios/Seasign/Sync/SyncRules.swift). Raise them to 2000 characters, 2000 characters and 4000 UTF-16 units (sync keeps its two-units-per-character room). The excerpt on the reading screen (ios/Seasign/Reading/ReadingView.swift) scrolls when it does not fit; the title and the link to the site stay reachable. Not in scope: AI search's own excerpt limit (MAX_EXCERPT in api/src/llm/results.ts stays 300); fetching article pages (the app still shows only what the feed carries). Check any request-size or row-size cap that the larger excerpt could now hit (sync body limits, the saved-items batch) and say what you found. The hard rule on AI is untouched.

## Acceptance criteria

- [ ] A feed item with a 5000-character description comes back from POST /v1/feed with a 2000-character excerpt, cut on a character boundary as now; a test pins it
- [ ] The phone keeps up to 2000 characters of an excerpt in the feed, history and saved items; tests pin it
- [ ] POST /v1/sync/saved-items accepts an excerpt of 4000 UTF-16 units and refuses 4001; the spec and the Swift client are regenerated and the app builds
- [ ] On the reading screen a 2000-character excerpt scrolls and the read-on-site link is still reachable; a short excerpt looks as before; screenshots of both on the T218 Test simulator (never launch the app on iPhone 17 or iPhone 16 Pro Max)
- [ ] npm test and npx tsc --noEmit pass in api/; xcodebuild test passes on the T218 Test simulator (id 82EABBFC-8804-41A0-BFCF-11084BC77A82)

## Relevant files

- api/src/lib/feed-parse.ts
- api/src/routes/sync.ts
- ios/Seasign/Feed/FeedRules.swift
- ios/Seasign/Sync/SyncRules.swift
- ios/Seasign/Reading/ReadingView.swift

## What's been tried


## Log

- 2026-12-03T01:14:49Z [li] created (todo)
- 2026-12-03T01:15:02Z [implementer-1] status: todo → in-progress — claimed by implementer-1
- 2026-12-03T01:22:01Z [implementer-1] API: MAX_EXCERPT in api/src/lib/feed-parse.ts 300 -> 2000 (AI search's MAX_EXCERPT in src/llm/results.ts left at 300); saved-items excerpt cap in src/routes/sync.ts 1200 -> 4000 UTF-16 units; FeedItem.excerpt spec description updated. Tests: feed.test.ts route test (5000 one-unit chars -> 1999 + ellipsis = 2000; 2500 emoji -> 999 emoji + ellipsis, well-formed), feed-parse.test.ts uses MAX_EXCERPT, sync.test.ts 4000 passes / 4001 refused / 2000 emoji passes, plus a saved row at every field's cap in 3-byte characters pushed and pulled (34,070 bytes JSON, under the 64 KB body cap). npm run openapi: 3 lines changed in openapi.json.
- 2026-12-03T01:34:07Z [implementer-1] Phone: SiteText.excerptLimit 600 -> 2000 (feed cache, history and saved all clean through it), SyncCaps.savedExcerpt 1200 -> 4000, SyncFakeServer cap follows. New tests FeedModelTests.anExcerptKeepsUpTo2000Characters (API item of 5000 emoji -> 1999 + ellipsis in entries, HistoryList.visible, ReadingItem, FeedStore and after relaunch; exactly 2000 kept whole) and SavedModelTests.aSavedExcerptKeepsUpTo2000Characters. SyncRound5Tests and SyncRestoreTests over-cap excerpts grown from 450 to 1400 conjuncts (4200 units) so they stay over the new cap. Reading screen: no layout change; the whole page was already one ScrollView, so a 2000-character excerpt scrolls with the title above and the read-on-site link below, both reachable by scrolling (I read 'stay reachable' as reachable, not pinned). DEBUG -debugLongExcerpt YES (with -debugFeed) gives the first sample article a 2000-character summary.
- 2026-12-03T01:34:08Z [implementer-1] Verified: api npx tsc --noEmit clean; npm test 'Test Files 36 passed (36), Tests 2317 passed (2317)' (a first run had 1 timeout in rate-limit.test.ts notify group while xcodebuild was compiling at the same time; passed on rerun alone). xcodebuild test on T218 Test (iOS 27.2): 'Test run with 1370 tests in 154 suites passed', TEST SUCCEEDED. Not run on the iOS 18.3 runtime (only the T218 simulator was allowed this session). Screenshots on T218 Test: scratchpad t264-shots (long excerpt top, middle, bottom with link; short excerpt).
- 2026-12-03T01:34:08Z [implementer-1] Size caps: worst saved row at every field's cap in 3-byte characters is 34,070 bytes of JSON (was 25,670), under the 64 KB body cap alone; the phone's estimatedBytes (2x UTF-8) for such a row is over maxPushBytes 60,000, but batches() always sends a row alone when it is first, so it still goes (real size 34 KB). Pull pages: about 15 such rows per 512 KiB page (was 20), 1000 saved + 1000 deletions about 77 pages, under maxPagesPerPull 100. Per account about 34 MB at worst (was 26). POST /v1/feed response worst case 300 items x 2000 units, about 1.8 MB if every char were 3-byte (typical far less); the phone reads it with no byte cap. KV feed cache: per site 30 items, well under KV's 25 MiB; existing cache entries (30-minute TTL) keep 300-character excerpts until they expire, and FeedItem.update replaces the stored excerpt on the next fetch. D1 row size (2 MB) not near.
- 2026-12-03T01:36:21Z [implementer-1] status: in-progress → review
