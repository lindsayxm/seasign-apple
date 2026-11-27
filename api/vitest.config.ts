import { cloudflareTest, readD1Migrations } from "@cloudflare/vitest-plugin";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { defineConfig } from "vitest/config";

const here = dirname(fileURLToPath(import.meta.url));

export default defineConfig({
  plugins: [
    cloudflareTest(async () => ({
      wrangler: { configPath: "./wrangler.jsonc" },
      // The test D1 starts empty: the migrations are read here, in Node, and a
      // test file that uses the database applies them with
      // applyD1Migrations(env.DB, env.TEST_MIGRATIONS).
      // BETTER_AUTH_SECRET is a test-only value that exists nowhere else; the
      // real one is set by the user at deploy (task 13).
      miniflare: {
        bindings: {
          TEST_MIGRATIONS: await readD1Migrations(join(here, "migrations")),
          BETTER_AUTH_SECRET: "test-only-better-auth-secret-not-used-anywhere-else-0123456789",
          // Task 222: a test-only calendar-link key (32 bytes, base64), used nowhere else.
          SYNC_ENCRYPTION_KEY: "dGVzdC1vbmx5LXN5bmMta2V5LTIyMi0wMTIzNDU2Nzg=",
        },
      },
    })),
  ],
});
