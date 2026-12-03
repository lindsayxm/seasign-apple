---
id: 263
title: API: an arXiv listing page is followed through arXiv's own feed
status: done
owner: lead
depends_on: []
created: 2026-12-03T00:50:41Z
updated: 2026-12-03T01:20:13Z
---

## Goal

The user (2026-12-02) could not add https://arxiv.org/list/cs.SD/recent: POST /v1/sites/resolve answers mode links with linkCount 0, because the listing's links read 'arXiv:2612.02041' with the title in a separate element, and the page advertises no feed. arXiv publishes a feed per category at https://rss.arxiv.org/rss/<category> (checked: 200, RSS, 34 items for cs.SD). Resolve maps an arxiv.org /list/<category>/... address to that feed, built by the server; if the feed does not answer, the page is read as before.

## Acceptance criteria

- [x] POST /v1/sites/resolve for an arxiv.org /list/<category>/recent address answers mode feed with feedUrl https://rss.arxiv.org/rss/<category> and the page address unchanged as url
- [x] When the arXiv feed fails, the page is read as before; other hosts and other arxiv.org paths are untouched
- [x] npm test and npx tsc --noEmit pass; the response shape is unchanged, so no spec or client regeneration

## Relevant files

- api/src/routes/sites.ts
- api/test/sites.test.ts

## What's been tried


## Log

- 2026-12-03T00:50:41Z [li] created (todo)
- 2026-12-03T00:50:41Z [lead] status: todo → in-progress — claimed by lead
- 2026-12-03T00:51:48Z [lead] arxivFeedFor in api/src/routes/sites.ts; four tests in api/test/sites.test.ts. npm test: 36 files, 2315 tests passed; npx tsc --noEmit exit 0. Live against local wrangler dev: resolve of https://arxiv.org/list/cs.SD/recent answers mode feed, feedUrl https://rss.arxiv.org/rss/cs.SD; POST /v1/feed with it returns articles with real titles. Response shape unchanged, no spec change. Known limit: arXiv's feed carries only the latest daily announcement and is empty on days arXiv announces nothing (weekends). Not determined: why the user could add this page before; the link reader has not changed since task 7.
- 2026-12-03T00:51:48Z [lead] status: in-progress → review
- 2026-12-03T01:19:34Z [lead] criterion 1 met: POST /v1/sites/resolve for an arxiv.org /list/<category>/recent address answers mode feed with feedUrl https://rss.arxiv.org/rss/<category> and the page address unchanged as url
- 2026-12-03T01:19:37Z [lead] criterion 2 met: When the arXiv feed fails, the page is read as before; other hosts and other arxiv.org paths are untouched
- 2026-12-03T01:19:38Z [lead] criterion 3 met: npm test and npx tsc --noEmit pass; the response shape is unchanged, so no spec or client regeneration
- 2026-12-03T01:19:45Z [lead] review: pass. Clean export of 0d3bddb: npm test 36 files / 2315 tests passed, tsc --noEmit exit 0, npm run openapi gives a spec identical to the committed one. arxivFeedFor probed with 28 addresses: exact host match (after www.), so look-alikes, trailing dot, IDN and export.arxiv.org are untouched; credentials and ports are refused earlier by checkedUrl; percent-encoded and dot-dot paths cannot match the [A-Za-z-] class; the built URL is always https://rss.arxiv.org/rss/ plus letters, hyphens and at most one dot. rss.arxiv.org answers 400 for bogus categories, so they fall back to the page. Mutation run on sites.test.ts: always-null, no host check, a [^/]+ category, no /list/ anchor and no try/catch are each caught; a suffix host match (endsWith arxiv.org) and a looser category class survive (low, test gap only). Low: fallback tested only with a 503, not a hang or a 200 non-feed; the arXiv try adds up to 6 s before the 8 s page read, no route deadline; feedUrl description at sites.ts:55-57 does not mention a feed the server chose (doc only, needs a regen).
- 2026-12-03T01:20:13Z [lead] status: review → done
