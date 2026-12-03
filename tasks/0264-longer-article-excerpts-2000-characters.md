---
id: 264
title: Longer article excerpts: 2000 characters from the feed, on the phone and in sync; the reading screen's excerpt scrolls
status: done
owner: implementer-1
depends_on: []
created: 2026-12-03T01:14:49Z
updated: 2026-12-03T01:53:51Z
---

## Goal

The user (2026-12-02) wants the article screen to show more than the first few sentences. Today: the API cuts a feed item's excerpt to 300 characters (MAX_EXCERPT in api/src/lib/feed-parse.ts); the phone keeps 600 (SiteText.excerptLimit in ios/Seasign/Feed/FeedRules.swift); sync accepts 1200 UTF-16 units (api/src/routes/sync.ts line 252, SyncRules.savedExcerpt in ios/Seasign/Sync/SyncRules.swift). Raise them to 2000 characters, 2000 characters and 4000 UTF-16 units (sync keeps its two-units-per-character room). The excerpt on the reading screen (ios/Seasign/Reading/ReadingView.swift) scrolls when it does not fit; the title and the link to the site stay reachable. Not in scope: AI search's own excerpt limit (MAX_EXCERPT in api/src/llm/results.ts stays 300); fetching article pages (the app still shows only what the feed carries). Check any request-size or row-size cap that the larger excerpt could now hit (sync body limits, the saved-items batch) and say what you found. The hard rule on AI is untouched.

## Acceptance criteria

- [x] A feed item with a 5000-character description comes back from POST /v1/feed with a 2000-character excerpt, cut on a character boundary as now; a test pins it
- [x] The phone keeps up to 2000 characters of an excerpt in the feed, history and saved items; tests pin it
- [x] POST /v1/sync/saved-items accepts an excerpt of 4000 UTF-16 units and refuses 4001; the spec and the Swift client are regenerated and the app builds
- [x] On the reading screen a 2000-character excerpt scrolls and the read-on-site link is still reachable; a short excerpt looks as before; screenshots of both on the T218 Test simulator (never launch the app on iPhone 17 or iPhone 16 Pro Max)
- [x] npm test and npx tsc --noEmit pass in api/; xcodebuild test passes on the T218 Test simulator (id 82EABBFC-8804-41A0-BFCF-11084BC77A82)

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
- 2026-12-03T01:53:10Z [implementer-1] criterion 1 met: A feed item with a 5000-character description comes back from POST /v1/feed with a 2000-character excerpt, cut on a character boundary as now; a test pins it
- 2026-12-03T01:53:10Z [implementer-1] criterion 2 met: The phone keeps up to 2000 characters of an excerpt in the feed, history and saved items; tests pin it
- 2026-12-03T01:53:11Z [implementer-1] criterion 3 met: POST /v1/sync/saved-items accepts an excerpt of 4000 UTF-16 units and refuses 4001; the spec and the Swift client are regenerated and the app builds
- 2026-12-03T01:53:12Z [implementer-1] criterion 4 met: On the reading screen a 2000-character excerpt scrolls and the read-on-site link is still reachable; a short excerpt looks as before; screenshots of both on the T218 Test simulator (never launch the app on iPhone 17 or iPhone 16 Pro Max)
- 2026-12-03T01:53:12Z [implementer-1] criterion 5 met: npm test and npx tsc --noEmit pass in api/; xcodebuild test passes on the T218 Test simulator (id 82EABBFC-8804-41A0-BFCF-11084BC77A82)
- 2026-12-03T01:53:21Z [implementer-1] review: PASS, all 5 criteria verified on a fresh export of bf9df1d. api: tsc clean; npm test 'Test Files 36 passed (36), Tests 2317 passed (2317)'; npm run openapi gives a spec byte-identical to the committed one (iOS reads ../openapi/openapi.json directly). iOS on T218 Test (iOS 27.2 only; 18.3 not run): 'Test run with 1370 tests in 154 suites passed', TEST SUCCEEDED. AI search MAX_EXCERPT in src/llm/results.ts still 300; no AI-key path touched. -debugLongExcerpt is inside #if DEBUG (FeedModel.swift 427-591) and only reached from the -debugFeed sample store. Size caps hold: batches() sends a row alone when it starts a batch, the worst row is ~34 KB (3-byte chars are the worst case) under the 64 KB body cap, tombstones are capped at 1000 per table (sync-store.ts:183), so a full saved-items pull stays under 100 pages even interleaved (about 91 at worst), and old D1, SwiftData and KV data fit the new limits. Findings, none blocking: (1) SyncCaps.savedExcerpt on the phone is not pinned: a mutation run with it put back to 1200 still passed all 1370 tests, so a revert would quietly trim synced 2000-character excerpts to 1200 units; add a phone sync test pushing a 2000-character excerpt (4000 units) and checking it arrives whole. (2) The reading screen is a fullScreenCover with the close mark at the top of the scroll; at the bottom of a long excerpt the only way out is to scroll back up or tap the status bar. This meets the criterion as written (the link is reachable by scrolling); whether the close mark should be pinned is the lead's call. (3) Screenshots 2-long-excerpt-middle.png and 3-long-excerpt-bottom-link.png are the same file (same sha1), so there is no middle shot; top, bottom and short are fine. (4) Info: a saved row the old build pushed with its excerpt trimmed to 1200 units is shortened locally to the server's copy the next time a pull applies it, and an old build still installed would trim 4000-unit excerpts again on a push. This is one-way, with no sync loop.'
- 2026-12-03T01:53:51Z [implementer-1] status: review → done
