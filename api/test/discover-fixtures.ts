// Anthropic responses for the /v1/discover tests, written by hand in the shape
// Anthropic documents (read 2026-11-15): the web search tool page and the
// errors page. Anthropic was never called and no key is real. The other three
// providers were removed with task 224 (AI search runs on Seasign's own Claude
// key).

/** An obviously fake ANTHROPIC_API_KEY, given to the Worker as a binding in the tests. Its tail is checked too. */
export const FAKE_KEY = "fake-llm-key-NOT-REAL-0000-tail9k7q";
export const KEY_TAIL = "tail9k7q";
export const KEY_PREFIX = "fake-llm";

/** Monday 16 November 2026, 15:00 UTC. */
export const NOW = new Date("2026-11-16T15:00:00Z");

/** The one URL the Worker may send a search to. */
export const ANTHROPIC_URL = "https://api.anthropic.com/v1/messages";

export type Cite = { url: string; title: string; date?: string };

/** What the web search found, as Anthropic's metadata gives it (`date` is `page_age`). */
export const CITES: Cite[] = [
  { url: "https://news.example.com/science/tide-pools-warming", title: "Tide pools are warming faster than expected - Example News", date: "2026-11-14" },
  { url: "https://observatory.example.org/news/first-light/", title: "First light for the new telescope", date: "2026-11-15" },
  { url: "https://10.0.0.5/internal/report", title: "Internal" },
  { url: "http://plain.example.net/story-about-tides", title: "A story about tides" },
  { url: "https://news.example.com/science/old-story", title: "Old", date: "2026-10-01" },
  { url: "https://journal.example.com/future-paper", title: "Future" },
];

/** The model's JSON items: two good, and one of each kind that must be dropped or corrected. */
export const MODEL_ITEMS = [
  {
    title: "Tide pools are warming faster than expected",
    url: "https://news.example.com/science/tide-pools-warming",
    source: "Example News",
    published: "2026-11-14",
    description: "A survey of 40 tide pools found summer temperatures rising twice as fast as the open sea.",
    interest: 0,
  },
  {
    // Written by the model with www, a tracking parameter and no trailing slash: matched, and the provider's spelling returned.
    title: "New telescope sees first light &amp; it's sharp",
    url: "https://www.observatory.example.org/news/first-light?utm_source=ai",
    source: "Observatory News",
    published: "Nov 15, 2026",
    description: "The observatory released its <b>first images</b>.",
    interest: "new telescopes",
  },
  // Not among the citations: invented.
  { title: "An invented story", url: "https://made-up.example.net/story", source: "Nowhere", published: null, description: "x", interest: 0 },
  // Cited, but a private address.
  { title: "Internal report", url: "https://10.0.0.5/internal/report", source: "Intranet", published: null, description: "x", interest: 0 },
  // No link.
  { title: "No link at all", source: "Nowhere", published: null, description: "x", interest: 0 },
  // Not a web link.
  { title: "Not https", url: "javascript:alert(1)", source: "Nowhere", published: null, description: "x", interest: 0 },
  // Cited over http: returned as https.
  { title: "A story about tides", url: "http://plain.example.net/story-about-tides", source: "", published: "2 days ago", description: "", interest: 7 },
  // Older than the window.
  { title: "An old story", url: "https://news.example.com/science/old-story", source: "Example News", published: "2026-10-01", description: "x", interest: 0 },
  // Dated in the future: the date is dropped.
  { title: "A paper from the future", url: "https://journal.example.com/future-paper", source: "Journal", published: "2027-03-01", description: "x", interest: 1 },
  // The same page again.
  { title: "Duplicate", url: "https://news.example.com/science/tide-pools-warming/", source: "Example News", published: null, description: "x", interest: 0 },
];

/** What the route returns for MODEL_ITEMS with CITES and interests ["tide pools", "new telescopes"]. */
export const EXPECTED_ITEMS = [
  {
    title: "Tide pools are warming faster than expected",
    link: "https://news.example.com/science/tide-pools-warming",
    source: "Example News",
    published: "2026-11-14T00:00:00Z",
    excerpt: "A survey of 40 tide pools found summer temperatures rising twice as fast as the open sea.",
    interest: "tide pools",
  },
  {
    title: "New telescope sees first light & it's sharp",
    link: "https://observatory.example.org/news/first-light/",
    source: "Observatory News",
    published: "2026-11-15T00:00:00Z",
    excerpt: "The observatory released its <b>first images</b>.",
    interest: "new telescopes",
  },
  {
    title: "A story about tides",
    link: "https://plain.example.net/story-about-tides",
    source: "plain.example.net",
    published: null,
    excerpt: null,
    interest: null,
  },
  {
    title: "A paper from the future",
    link: "https://journal.example.com/future-paper",
    source: "Journal",
    published: null,
    excerpt: "x",
    interest: "new telescopes",
  },
];

export const modelJson = (items: unknown[] = MODEL_ITEMS) => JSON.stringify({ items });

// ---------------------------------------------------------------------------
// The success body

export function anthropicBody(text: string, cites: Cite[] = CITES): unknown {
  // Citations split the answer into several text blocks; the JSON is split across two here.
  const cut = Math.floor(text.length / 2);
  return {
    id: "msg_01XFDUDYJgAACzvnptvVoYEL",
    type: "message",
    role: "assistant",
    model: "claude-haiku-5-5",
    content: [
      { type: "text", text: "I'll search for recent news on these interests." },
      { type: "server_tool_use", id: "srvtoolu_01WYG3ziw53XMcoyKL4XcZmE", name: "web_search", input: { query: "tide pools news" } },
      {
        type: "web_search_tool_result",
        tool_use_id: "srvtoolu_01WYG3ziw53XMcoyKL4XcZmE",
        content: cites.map((cite) => ({
          type: "web_search_result",
          url: cite.url,
          title: cite.title,
          encrypted_content: "EqgfCioIARgBIiQ3YTAwMjY1Mi1mZjM5LTQ1NGUtODgxNC1kNjNjNTk1ZWI3Y...",
          page_age: cite.date ?? null,
        })),
      },
      { type: "server_tool_use", id: "srvtoolu_02", name: "web_search", input: { query: "telescope first light" } },
      { type: "web_search_tool_result", tool_use_id: "srvtoolu_02", content: { type: "web_search_tool_result_error", error_code: "max_uses_exceeded" } },
      { type: "text", text: text.slice(0, cut) },
      {
        type: "text",
        text: text.slice(cut),
        citations: [
          {
            type: "web_search_result_location",
            url: cites[0]?.url ?? "https://news.example.com/",
            title: cites[0]?.title ?? "",
            encrypted_index: "Eo8BCioIAhgBIiQyYjQ0OWJmZi1lNm..",
            cited_text: "A survey of 40 tide pools found summer temperatures rising...",
          },
        ],
      },
    ],
    stop_reason: "end_turn",
    usage: { input_tokens: 6039, output_tokens: 931, server_tool_use: { web_search_requests: 1 } },
  };
}

// ---------------------------------------------------------------------------
// Error bodies, as Anthropic documents them (read again 2026-11-16; the URLs
// are in the adapter's classifyError), one quoting the key.

type ErrorCase = { status: number; body: unknown };

export const ERRORS: { invalidKey: ErrorCase; rateLimited: ErrorCase[]; quota: ErrorCase[]; server: ErrorCase } = {
    invalidKey: { status: 401, body: { type: "error", error: { type: "authentication_error", message: `invalid x-api-key ${FAKE_KEY}` } } },
    rateLimited: [
      { status: 429, body: { type: "error", error: { type: "rate_limit_error", message: "Number of request tokens has exceeded your per-minute rate limit" } } },
      // A ramp limit (the docs give the code and the gist of the message, not its words).
      {
        status: 429,
        body: {
          type: "error",
          error: { type: "rate_limit_error", message: "Ramp limit exceeded: your current ramp limit is 50,000 input tokens per minute.", details: { error_code: "ramp_limit_exceeded" } },
          request_id: "req_018EeWyXxfu5pfWkrYcMdjWG",
        },
      },
    ],
    quota: [
      { status: 402, body: { type: "error", error: { type: "billing_error", message: "Billing problem" } } },
      { status: 400, body: { type: "error", error: { type: "invalid_request_error", message: "Your credit balance is too low to access the Anthropic API." } } },
      // The tier's monthly spend cap: a 429 rate_limit_error told apart by details.error_code.
      {
        status: 429,
        body: {
          type: "error",
          error: {
            type: "rate_limit_error",
            message:
              "You have reached your API usage limits: your organization has crossed its monthly API usage threshold, set based on your organization's API tier. You will regain access on 2026-12-01 at 00:00 UTC.",
            details: { error_code: "enforced_spend_limit_reached" },
          },
          request_id: "req_018EeWyXxfu5pfWkrYcMdjWG",
        },
      },
      // A spend limit the user set, on the organization and on a workspace.
      {
        status: 400,
        body: {
          type: "error",
          error: { type: "invalid_request_error", message: "You have reached your specified API usage limits. You will regain access on 2026-12-01 at 00:00 UTC." },
        },
      },
      {
        status: 400,
        body: {
          type: "error",
          error: { type: "invalid_request_error", message: "You have reached your specified workspace API usage limits. You will regain access on 2026-12-01 at 00:00 UTC." },
        },
      },
    ],
    server: { status: 529, body: { type: "error", error: { type: "overloaded_error", message: "Overloaded" } } },
};
