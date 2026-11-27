import { app } from "./app.ts";
import { morningRefresh } from "./lib/morning-refresh.ts";

export default {
  fetch: app.fetch,
  // The Cron Trigger morning refresh (task 225; the schedule is `triggers.crons`
  // in wrangler.jsonc). Followed sites only, for accounts with an active
  // entitlement; never AI. `morningRefresh` never throws, and the clock is the
  // real one, not the schedule's time, since the entitlement check is about now.
  async scheduled(_controller, env, _ctx) {
    await morningRefresh(env, Date.now());
  },
} satisfies ExportedHandler<CloudflareBindings>;
