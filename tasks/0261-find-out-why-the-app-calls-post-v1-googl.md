---
id: 261
title: Find out why the app calls POST /v1/google/events so often
status: backlog
owner: 
depends_on: []
created: 2026-12-03T00:15:54Z
updated: 2026-12-03T00:15:54Z
---

## Goal

On 2026-12-02 the local wrangler dev log showed 4217 POST /v1/google/events calls (all 200) from the app on the iPhone 17 simulator against 59 GET /v1/sky, in roughly a day of the server running. Find what drives the calls (number of calendars, a refresh loop, a retry) and decide whether it is a bug.

## Acceptance criteria

- [ ] The cause is named with file and line, and the expected call rate is stated
- [ ] If it is a loop, a test pins the fix; xcodebuild test passes

## Relevant files


## What's been tried


## Log

- 2026-12-03T00:15:54Z [li] created (backlog)
