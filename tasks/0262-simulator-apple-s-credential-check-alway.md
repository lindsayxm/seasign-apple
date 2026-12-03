---
id: 262
title: Simulator: Apple's credential check always says revoked, which signs the person out right after sign-in
status: done
owner: lead
depends_on: []
created: 2026-12-03T00:32:44Z
updated: 2026-12-03T01:17:29Z
---

## Goal

On 2026-12-02 the user's first real Sign in with Apple in the iPhone 17 simulator succeeded on the server (200), then the app signed itself out at once. The simulator log: 'This device is not trusted, returning REVOKED credential state' (AKAuthenticationError -7084). AccountModel.checkAppleSignIn treats revoked as the account being gone. In Simulator builds only, the live provider in ios/Seasign/Account/AppleSignIn.swift answers unknown for revoked/notFound; device builds are unchanged.

## Acceptance criteria

- [x] In a Simulator build a signed-in person stays signed in after the app becomes active
- [x] Device builds still answer revoked for .revoked and .notFound (the code path is unchanged outside targetEnvironment(simulator))
- [x] xcodebuild test passes

## Relevant files

- ios/Seasign/Account/AppleSignIn.swift

## What's been tried


## Log

- 2026-12-03T00:32:44Z [li] created (todo)
- 2026-12-03T00:32:44Z [lead] status: todo → in-progress — claimed by lead
- 2026-12-03T00:33:57Z [lead] Fix in ios/Seasign/Account/AppleSignIn.swift: under targetEnvironment(simulator) the live provider answers unknown for revoked/notFound. Simulator build succeeded (generic iOS Simulator destination). NOT run: xcodebuild test, because the user is using the app on the iPhone 17 simulator and a test run would replace it; and the user's retry of the sign-in. Stays in-progress until both are done.
- 2026-12-03T00:46:29Z [lead] The user confirmed on 2026-12-02 that sign-in now holds in the iPhone 17 simulator (build installed by the lead at the user's request). xcodebuild test on T218 Test (iOS 27.2): 1368 tests in 154 suites passed, TEST SUCCEEDED. The simulator branch itself has no unit test (it wraps Apple's live call). Not run on iOS 18.3.1.
- 2026-12-03T00:46:29Z [lead] status: in-progress → review
- 2026-12-03T01:17:28Z [lead] criterion 1 met: In a Simulator build a signed-in person stays signed in after the app becomes active
- 2026-12-03T01:17:28Z [lead] criterion 2 met: Device builds still answer revoked for .revoked and .notFound (the code path is unchanged outside targetEnvironment(simulator))
- 2026-12-03T01:17:29Z [lead] criterion 3 met: xcodebuild test passes
- 2026-12-03T01:17:29Z [lead] Review (reviewer subagent, code read at 9594f9f, no build at the lead's instruction): pass. Criteria 1 and 2 hold on reading: checkAppleSignIn is the only caller and acts only on .revoked; the #else branch is the old line. Criterion 3 is the lead's own run (1368 tests, T218 Test, iOS 27.2); iOS 18.3.1 not run. Low findings: the comment overstated one observation and left out notFound (fixed by the lead, comment only); a real revocation is never noticed on a simulator; a pure mapping function would make both branches testable (not done). Nit: 9594f9f also carried the file of task 261.
- 2026-12-03T01:17:29Z [lead] status: review → done
