---
id: 263
title: API: an arXiv listing page is followed through arXiv's own feed
status: review
owner: lead
depends_on: []
created: 2026-12-03T00:50:41Z
updated: 2026-12-03T00:51:48Z
---

## Goal

The user (2026-12-02) could not add https://arxiv.org/list/cs.SD/recent: POST /v1/sites/resolve answers mode links with linkCount 0, because the listing's links read 'arXiv:2612.02041' with the title in a separate element, and the page advertises no feed. arXiv publishes a feed per category at https://rss.arxiv.org/rss/<category> (checked: 200, RSS, 34 items for cs.SD). Resolve maps an arxiv.org /list/<category>/... address to that feed, built by the server; if the feed does not answer, the page is read as before.

## Acceptance criteria

- [ ] POST /v1/sites/resolve for an arxiv.org /list/<category>/recent address answers mode feed with feedUrl https://rss.arxiv.org/rss/<category> and the page address unchanged as url
- [ ] When the arXiv feed fails, the page is read as before; other hosts and other arxiv.org paths are untouched
- [ ] npm test and npx tsc --noEmit pass; the response shape is unchanged, so no spec or client regeneration

## Relevant files

- api/src/routes/sites.ts
- api/test/sites.test.ts

## What's been tried


## Log

- 2026-12-03T00:50:41Z [li] created (todo)
- 2026-12-03T00:50:41Z [lead] status: todo → in-progress — claimed by lead
- 2026-12-03T00:51:48Z [lead] arxivFeedFor in api/src/routes/sites.ts; four tests in api/test/sites.test.ts. npm test: 36 files, 2315 tests passed; npx tsc --noEmit exit 0. Live against local wrangler dev: resolve of https://arxiv.org/list/cs.SD/recent answers mode feed, feedUrl https://rss.arxiv.org/rss/cs.SD; POST /v1/feed with it returns articles with real titles. Response shape unchanged, no spec change. Known limit: arXiv's feed carries only the latest daily announcement and is empty on days arXiv announces nothing (weekends). Not determined: why the user could add this page before; the link reader has not changed since task 7.
- 2026-12-03T00:51:48Z [lead] status: in-progress → review
