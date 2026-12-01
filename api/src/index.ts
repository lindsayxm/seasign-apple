import { app } from "./app.ts";
import { morningRefresh } from "./lib/morning-refresh.ts";

export default {
  fetch: app.fetch,
  // The Cron Trigger morning refresh (task 225; the schedule is `triggers.crons`
  // in wrangler.jsonc). Followed sites of any account (task 256: no
  // subscription check); never AI, never Apple. `morningRefresh` never throws.
  // Until task 256 the run also cleared expired rows of `ai_search_marks`;
  // nothing has written that table since task 255, so the step is gone (the
  // table stays).
  async scheduled(_controller, env, _ctx) {
    await morningRefresh(env, Date.now());
  },
} satisfies ExportedHandler<CloudflareBindings>;
