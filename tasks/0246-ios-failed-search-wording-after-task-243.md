---
id: 246
title: iOS: failed-search wording after task 243 (a failed search uses up the day)
status: in-progress
owner: implementer-4
depends_on: [245]
created: 2026-11-30T22:50:55Z
updated: 2026-11-30T23:32:54Z
---

## Goal

After task 243 any search that reached Anthropic uses up the day. The user told the lead on 2026-11-30 to update these lines (memory/decisions/2026-11-30-user-decisions.md). In ios/Seasign/AISearch/AIRules.swift (AISearchProblem.message): the provider-error line (502) becomes 'The search couldn't be completed. It counts as today's search.'; the server-error line (500) becomes 'Seasign's server had a problem with the search. It may count as today's search.'; the 503 line stays ('AI search isn't available right now. Try again later.': a 503 is refused before the call and uses nothing). Check what the phone does after a 502, 504 or 500: it must not offer or schedule a retry the same UTC day as if it would work, and a 429 daily_limit_reached that follows a disconnect may later become 200 kept: true, so the phone must still ask for the kept result on the next open (read AISearchModel and the task 230 entry in memory/architecture.md; change only what is wrong, with tests). HARD RULE: no AI on a lapsed subscription; the one send site and its checks are not loosened.

## Acceptance criteria

- [ ] The two strings read as given, tests updated; a test for the retry behaviour after 502/504/500 and for kept-after-429
- [ ] xcodebuild test passes on both runtimes

## Relevant files

- ios/Seasign/AISearch/AIRules.swift
- ios/Seasign/AISearch/AISearchModel.swift

## What's been tried


## Log

- 2026-11-30T22:50:55Z [li] created (backlog)
- 2026-11-30T23:32:53Z [li] status: backlog → todo
- 2026-11-30T23:32:54Z [implementer-4] status: todo → in-progress — claimed by implementer-4
