// Secrets the Worker reads, declared for the type checker only. No value is in
// the repository: the user sets each one at deploy with `wrangler secret put`
// (task 156; plan plans/2026-11-19-google-calendar-push.md, task D).
//
// They are optional on purpose. Without them the APNs sender reports "not
// configured" and the webhook still answers 200, so `wrangler dev` and the
// tests run without any secret. They are declared here rather than under
// `secrets.required` in wrangler.jsonc because that setting also changes what
// `wrangler dev` loads and makes `wrangler deploy` fail while one is missing;
// whether to adopt it is a deploy-time choice (task D).
interface CloudflareBindings {
  /** The APNs auth key: the PKCS#8 PEM text Apple gives as a download, BEGIN and END lines included. */
  APNS_KEY?: string;
  /** The key's 10-character Key ID from the Apple developer account. */
  APNS_KEY_ID?: string;
  /** The 10-character Apple Team ID that owns the key and the app. */
  APNS_TEAM_ID?: string;
  /**
   * Better Auth's signing secret (task 13): signs the session token the phone
   * holds and keys Better Auth's internal encryption. At least 32 random
   * characters; without it, or shorter, the three Better Auth calls under
   * /api/auth and every route behind requireSession answer 503 (src/auth.ts);
   * the rest of /api/auth is 404 either way. The tests set a test-only value
   * in vitest.config.ts.
   */
  BETTER_AUTH_SECRET?: string;
  // No In-App Purchase key is declared here since task 256: the app is free,
  // and the server no longer asks the App Store Server API about anything.
  // No AI provider key is declared here, and none may be (task 255; the hard
  // rule: Seasign never pays for AI). POST /v1/discover uses only the key the
  // person sends in that request; test/no-server-ai-key.test.ts fails if any
  // file under src/ names a server-side AI key.
  /**
   * The key that encrypts synced calendar links at rest (task 222,
   * src/lib/sync-crypto.ts): the standard base64 of exactly 32 random bytes
   * (for example `openssl rand -base64 32`). Never logged. Without it, or with
   * any other value, GET and POST /v1/sync/calendar-links answer 503
   * sync_unavailable and nothing is read or written; the other sync routes
   * work without it. Changing it makes every stored link unreadable (those
   * routes then answer 503), so it is set once. The tests set a test-only
   * value in vitest.config.ts.
   */
  SYNC_ENCRYPTION_KEY?: string;
  /**
   * The Sign in with Apple private key (task 223): the PKCS#8 PEM text of the
   * key made in the Apple developer account (Certificates, Identifiers &
   * Profiles, Keys, with Sign in with Apple enabled for the app's App ID),
   * BEGIN and END lines included. Signs the client secret with which
   * DELETE /v1/account exchanges the phone's authorization code and revokes
   * the person's Sign in with Apple tokens (src/lib/apple-revoke.ts). Never
   * logged. Without it, or without the two below, accounts are still
   * deleted and the answer says appleAccessRevoked: false.
   */
  APPLE_SIGN_IN_KEY?: string;
  /** The Sign in with Apple key's 10-character Key ID. */
  APPLE_SIGN_IN_KEY_ID?: string;
  /** The 10-character Apple Team ID that owns the key and the app (the client secret's `iss`). */
  APPLE_SIGN_IN_TEAM_ID?: string;
}
