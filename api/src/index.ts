import { app } from "./app.ts";
import { clearExpiredUseMarks, morningRefresh } from "./lib/morning-refresh.ts";

export default {
  fetch: app.fetch,
  // The Cron Trigger morning refresh (task 225; the schedule is `triggers.crons`
  // in wrangler.jsonc). Followed sites only, for accounts with an active
  // entitlement; never AI. `morningRefresh` never throws, and the clock is the
  // real one, not the schedule's time, since the entitlement check is about now.
  // The same run then clears expired AI-use marks (a plain delete of anonymous
  // rows, ai-use-marks.ts); each step never throws, so one cannot stop the other.
  async scheduled(_controller, env, _ctx) {
    const now = Date.now();
    await morningRefresh(env, now);
    await clearExpiredUseMarks(env.DB, now);
  },
} satisfies ExportedHandler<CloudflareBindings>;
