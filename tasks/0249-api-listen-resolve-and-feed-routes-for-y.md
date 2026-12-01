---
id: 249
title: API: Listen — resolve and feed routes for YouTube channels, YouTube playlists and podcast feeds; sync collection for listen links
status: in-progress
owner: implementer-1
depends_on: []
created: 2026-12-01T01:00:40Z
updated: 2026-12-01T01:00:40Z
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


## Log

- 2026-12-01T01:00:40Z [li] created (todo)
- 2026-12-01T01:00:40Z [implementer-1] status: todo → in-progress — claimed by implementer-1
