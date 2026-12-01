---
id: 259
title: API: bounds for free accounts (storage, write rate, refresh padding) and two small test gaps from the task 256 review
status: backlog
owner: 
depends_on: []
created: 2026-12-01T15:28:55Z
updated: 2026-12-01T15:28:55Z
---

## Goal

Since 2026-12-01 accounts are free. Facts from the task 256 review: an account can hold about 8.5 to 25 MB of saved items; requests are limited only per IP (sync 120 a minute, sign-in 20 a minute), with no per-account request limit and no cap on accounts; sync stores site addresses that checkedUrl refuses (private hosts, other ports), and about 500 such rows sorted together make a morning refresh run fetch nothing. Decide with the user what bounds to add before the deploy (for example a per-account write limit, sync refusing addresses the outbound helper would refuse, smaller text caps). Also: test the failure of the read before the deletion batch in DELETE /v1/account (api/src/routes/account.ts line 184).

## Acceptance criteria

- [ ] The lead has the user's decision on the bounds and each chosen bound has a test
- [ ] In api/: npm test passes and npx tsc --noEmit exits 0

## Relevant files

- api/src/routes/sync.ts
- api/src/lib/sync-store.ts
- api/src/lib/morning-refresh.ts
- api/test

## What's been tried


## Log

- 2026-12-01T15:28:55Z [li] created (backlog)
