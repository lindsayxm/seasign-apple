---
id: 251
title: API Listen: three small fixes from the task 249 review
status: in-progress
owner: implementer-1
depends_on: []
created: 2026-12-01T01:38:07Z
updated: 2026-12-01T01:38:07Z
---

## Goal

From the review of task 249 (probes in scratchpad t249rv-a7k3/api/test/zz-review-probe.test.ts). (1) api/src/lib/listen.ts:506 completeItems takes the cut position from text.toLowerCase(), but a letter such as U+0130 becomes two characters when lowercased, so a large podcast feed with such letters is cut mid-tag and answers not_feed: search the original text without lowercasing (case-insensitive match on the original). Test with a feed over 512 KB whose titles hold U+0130. (2) listen.ts:258 openYouTube checks only next.origin on a redirect: also refuse a redirect whose URL carries a username or password. (3) api/src/routes/sync.ts:318 listenLinkFits accepts any https address for a podcast canonical: apply the same host checks the feed route applies (no private or local hosts, not a YouTube-family host) so such a row is refused at sync with the fixed 400. Regenerate openapi/openapi.json only if a schema changed.

## Acceptance criteria

- [ ] A test for each, failing first; npm test and npx tsc --noEmit pass

## Relevant files

- api/src/lib/listen.ts
- api/src/routes/sync.ts

## What's been tried


## Log

- 2026-12-01T01:38:07Z [li] created (todo)
- 2026-12-01T01:38:07Z [implementer-1] status: todo → in-progress — claimed by implementer-1
