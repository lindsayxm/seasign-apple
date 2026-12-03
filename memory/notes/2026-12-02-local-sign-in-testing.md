# Testing Sign in with Apple against the local server (2026-12-02)

What it took to get the first real sign-in through in the iPhone 17 simulator. Each item was observed, not guessed.

1. **The App ID needs the capability.** Apple answered the password with "Invalid client." (`AKAuthenticationServerError -24000`, shown in the simulator log as "M2 missing (bad password)") until the user ticked Sign in with Apple on the App ID `technology.artisan.seasign` in the developer account. After Apple's sheet closed, the app saw the same code as a Cancel and showed nothing.
2. **The local server needs an auth secret.** Without `BETTER_AUTH_SECRET` (32 characters or more) in the local secrets file, `/api/auth/*` answers 503 `auth_unavailable`. The user sets it; a change needs a restart of `wrangler dev`.
3. **Start the server as `npx wrangler dev --port 8787 --host api.seasign.app`.** Plain `wrangler dev` labels outgoing requests `Cf-Worker: <name>.example.com`, and `https://appleid.apple.com/auth/keys` answers 403 to that (200 with `seasign.app`; checked with curl). Better Auth then refuses every token as "Invalid id token" with the reason swallowed (`verifyProviderIdToken` catches and returns false; the inner error was "Keys not found").
4. **The Simulator is not a trusted device.** Apple's credential check answers "revoked" there (`AKAuthenticationError -7084`), which signed the person out right after sign-in. Simulator builds now treat revoked and not-found as unknown (task 262, `ios/Seasign/Account/AppleSignIn.swift`); device builds are unchanged.

To see why Better Auth refuses a token, a temporary `console.warn` in the installed library's `oauth2/verify-id-token.mjs` catch block shows the reason without the token. Remove it afterwards (it was removed).

Unexplained from the same evening: while typing into the add-event popup the app was sent to the simulator's home screen several times (SpringBoard transition requests, twice with source HomeButton). The app process never died and the same build worked on T218 Test with sample data. The lead's guess is the Mac keyboard (Command stuck, so "h" becomes Home); not proven. The user chose to skip it.
