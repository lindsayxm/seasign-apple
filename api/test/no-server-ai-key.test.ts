/// <reference types="vite/client" />
import { env } from "cloudflare:workers";
import { describe, expect, it } from "vitest";
import wranglerConfig from "../wrangler.jsonc?raw";

// THE HARD RULE (task 255; plan plans/2026-12-01-free-app-own-ai-key.md):
// Seasign never pays for AI. The server holds no AI key and makes an AI call
// only with a key the person sent in that request. This file fails when any
// file under api/src names a server-side AI key, comments included (a comment
// that names one is how a reader would be led to set one), when the binding
// types declare one, when wrangler.jsonc sets one as a var, or when the test
// environment carries one.

/** Every file under src/, as text, comments and all. */
const SOURCES = import.meta.glob("../src/**/*.ts", { query: "?raw", import: "default", eager: true }) as Record<string, string>;

/**
 * A name of a server-side AI key: the provider names (and LLM / AI) followed
 * by a KEY or TOKEN or SECRET, or any `*_API_KEY`. None of the server's real
 * secrets (APNS_KEY, APPSTORE_KEY, APPLE_SIGN_IN_KEY, SYNC_ENCRYPTION_KEY,
 * BETTER_AUTH_SECRET) has this shape.
 */
const AI_KEY_NAME =
  /\b(?:ANTHROPIC|OPENAI|CLAUDE|GPT|GEMINI|GOOGLE_AI|PERPLEXITY|MISTRAL|COHERE|GROQ|XAI|DEEPSEEK|LLM|AI)_[A-Z0-9_]*(?:KEY|TOKEN|SECRET)\b|\b[A-Z0-9_]*_API_KEY\b/;
/** A read of an environment binding whose name mentions an AI provider, whatever its spelling. */
const AI_ENV_READ = /\benv\s*(?:\??\.\s*|\[\s*["'`])[A-Za-z0-9_]*(?:anthropic|openai|claude|gemini|perplexity|llm)/i;

const offending = (text: string) => text.split("\n").filter((line) => AI_KEY_NAME.test(line) || AI_ENV_READ.test(line));

describe("THE HARD RULE: no server-side AI key", () => {
  it("the scan reads every source file, and its patterns catch what they are for", () => {
    const files = Object.keys(SOURCES);
    expect(files.length).toBeGreaterThan(40);
    for (const file of ["../src/routes/discover.ts", "../src/env.d.ts", "../src/llm/anthropic.ts", "../src/llm/openai.ts", "../src/llm/http.ts", "../src/app.ts"]) {
      expect(files, file).toContain(file);
      expect(SOURCES[file]!.length, file).toBeGreaterThan(100);
    }
    // Planted samples: each must be caught.
    for (const planted of [
      "const key = c.env.ANTHROPIC_API_KEY;",
      "// set ANTHROPIC_API_KEY with wrangler secret put",
      "OPENAI_API_KEY?: string;",
      "const k = env.OPENAI_KEY",
      'const k = env["anthropicKey"]',
      "const k = c.env?.LLM_KEY",
      "GEMINI_API_KEY",
      "AI_SEARCH_KEY?: string;",
    ]) {
      expect(offending(planted), planted).toHaveLength(1);
    }
    // And the real secrets are not.
    for (const fine of ["APNS_KEY?: string;", "APPSTORE_KEY_ID?: string;", "APPLE_SIGN_IN_KEY?: string;", "SYNC_ENCRYPTION_KEY?: string;", "BETTER_AUTH_SECRET?: string;", 'headers: { "x-api-key": key }']) {
      expect(offending(fine), fine).toEqual([]);
    }
  });

  it("no file under api/src names a server-side AI key or reads one from the environment", () => {
    const found = Object.entries(SOURCES).flatMap(([file, text]) => offending(text).map((line) => `${file}: ${line.trim()}`));
    expect(found).toEqual([]);
  });

  it("wrangler.jsonc sets no AI key", () => {
    expect(offending(wranglerConfig)).toEqual([]);
  });

  it("the test environment carries no AI key", () => {
    const names = Object.keys(env as object);
    expect(names.length).toBeGreaterThan(5);
    expect(names.filter((name) => AI_KEY_NAME.test(name) || /anthropic|openai|llm/i.test(name))).toEqual([]);
  });
});
