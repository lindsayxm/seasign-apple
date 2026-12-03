---
id: 262
title: Simulator: Apple's credential check always says revoked, which signs the person out right after sign-in
status: in-progress
owner: lead
depends_on: []
created: 2026-12-03T00:32:44Z
updated: 2026-12-03T00:33:57Z
---

## Goal

On 2026-12-02 the user's first real Sign in with Apple in the iPhone 17 simulator succeeded on the server (200), then the app signed itself out at once. The simulator log: 'This device is not trusted, returning REVOKED credential state' (AKAuthenticationError -7084). AccountModel.checkAppleSignIn treats revoked as the account being gone. In Simulator builds only, the live provider in ios/Seasign/Account/AppleSignIn.swift answers unknown for revoked/notFound; device builds are unchanged.

## Acceptance criteria

- [ ] In a Simulator build a signed-in person stays signed in after the app becomes active
- [ ] Device builds still answer revoked for .revoked and .notFound (the code path is unchanged outside targetEnvironment(simulator))
- [ ] xcodebuild test passes

## Relevant files

- ios/Seasign/Account/AppleSignIn.swift

## What's been tried


## Log

- 2026-12-03T00:32:44Z [li] created (todo)
- 2026-12-03T00:32:44Z [lead] status: todo → in-progress — claimed by lead
- 2026-12-03T00:33:57Z [lead] Fix in ios/Seasign/Account/AppleSignIn.swift: under targetEnvironment(simulator) the live provider answers unknown for revoked/notFound. Simulator build succeeded (generic iOS Simulator destination). NOT run: xcodebuild test, because the user is using the app on the iPhone 17 simulator and a test run would replace it; and the user's retry of the sign-in. Stays in-progress until both are done.
