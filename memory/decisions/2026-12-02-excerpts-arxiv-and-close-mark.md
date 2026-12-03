# 2026-12-02: longer excerpts, arXiv listings, a pinned close mark

Decisions by the user on 2026-12-02 unless marked as the lead's.

- **Article excerpts are up to 2000 characters** (user: "raise the limit to 2000 characters across all three and make the excerpt area scroll if it doesnt fit"). The three: the API's feed excerpt (was 300), the phone's kept excerpt (was 600), sync's saved-item excerpt (was 1200 UTF-16 units, now 4000 to keep two units per character). Task 264.
  - Not changed (lead's call, told to the user): AI search's own 300-character description limit in `api/src/llm/results.ts`.
  - Rejected: fetching article pages for full text. The reading screen still shows only what the site's feed carries.
- **The reading screen's close mark stays on screen** while the page scrolls (the user answered "go ahead" to the lead's offer; the lead read that as covering this as well as an install, and said so). Task 265. Not decided: the same for History and the Settings-style pages.
- **An arXiv listing page is followed through arXiv's feed** for the category (`rss.arxiv.org/rss/<category>`), built by the server (lead's design; the user asked for the page to work). Task 263. Known limit: the feed carries only the latest daily announcement.
- **Dropped by the user:** a paid download without accounts ("i was just inquiring ... you can drop that"). The app stays free with an account before changing settings.
- **Simulator builds ignore Apple's "revoked" answer** (lead's fix, task 262); see `memory/notes/2026-12-02-local-sign-in-testing.md`.
