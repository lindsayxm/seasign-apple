// Shared types for AI search (`POST /v1/discover`, task 224).
//
// AI search runs on Seasign's own Claude API key, the Worker secret
// ANTHROPIC_API_KEY (plan plans/2026-11-27-two-tiers-and-own-ai-key.md). It is
// a credential that costs the project money: it is put only in Anthropic's
// auth header, and is never logged, stored, cached, echoed or put in an error
// message. Errors in this folder carry a fixed code and fixed text, never
// anything Anthropic said.

export const DISCOVER_ERRORS = ["invalid_key", "rate_limited", "quota_exceeded", "provider_error", "timeout"] as const;
export type DiscoverErrorCode = (typeof DISCOVER_ERRORS)[number];

/**
 * A call to Anthropic failed. The message is the code: nothing from Anthropic
 * and nothing of the key. (Its `billable` flag was removed by task 241: since
 * task 243 any call uses the account's day, billed or not, and nothing read it.)
 */
export class DiscoverFailure extends Error {
  readonly code: DiscoverErrorCode;
  constructor(code: DiscoverErrorCode) {
    super(code);
    this.name = "DiscoverFailure";
    this.code = code;
  }
}

/** What the adapter is asked for. The interests are user text and go into the prompt only as data. */
export type SearchQuery = {
  interests: string[];
  /** Today's date in the user's time zone, YYYY-MM-DD. */
  today: string;
  /** IANA time zone, when the app sent one. */
  timezone?: string;
};

/** A page the search returned or cited: Anthropic's metadata, not model text. */
export type Citation = {
  url: string;
  title?: string;
  /** When the page was first published, as given. Anthropic does not give it; kept for the result reader. */
  published?: string;
  /** When Anthropic says the page was last updated, as it gave it (`page_age`). */
  updated?: string;
};

/** What the adapter reads out of a successful response. */
export type ProviderOutput = {
  /** The model's answer text, all of it, in order. */
  text: string;
  /** Every URL Anthropic's own metadata says was found or cited. */
  citations: Citation[];
};

export type ProviderRequest = { url: string; headers: Record<string, string>; body: unknown };

export type Adapter = {
  id: "anthropic";
  /** The one host this adapter ever calls. */
  host: string;
  /** The model asked for. One constant. */
  model: string;
  /** The request to send. `key` goes into a header here and nowhere else. */
  buildRequest(key: string, query: SearchQuery): ProviderRequest;
  /** Reads a 2xx body. Throws DiscoverFailure("provider_error") when the envelope is not what Anthropic documents. */
  readResponse(body: unknown): ProviderOutput;
  /**
   * Maps a non-2xx answer to our code. `body` is the parsed error body (or
   * null); it is only compared against known codes, never copied anywhere.
   */
  classifyError(status: number, body: unknown): DiscoverErrorCode;
};
