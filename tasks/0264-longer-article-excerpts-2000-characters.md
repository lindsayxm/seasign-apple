---
id: 264
title: Longer article excerpts: 2000 characters from the feed, on the phone and in sync; the reading screen's excerpt scrolls
status: in-progress
owner: implementer-1
depends_on: []
created: 2026-12-03T01:14:49Z
updated: 2026-12-03T01:15:02Z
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
