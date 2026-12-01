# Runbook: after restoring the D1 database (sync epoch)

Task 241, 2026-11-30. For the operator (the user). Nothing here has been run against the real database; every command below acts on remote data, so it is run by the user, by hand, only when a restore is really needed.

## Why this step exists

Phones keep a cursor per synced collection. A restore of the `seasign` D1 database to an earlier point (D1 Time Travel "overwrites the database in place", Cloudflare's Time Travel page, read 2026-11-30) rolls back everything, including the sync counters and the `sync_epoch` row. Without the step below:

- a phone cannot tell rows the restore lost from rows deleted long ago, and the build before task 241 may remove its newest rows;
- a phone whose cursor is still below the restored counter (it pushed after its last pull) is never told, and the rows it pushed are never uploaded again.

The step sets the one sync epoch (`sync_epoch`, a single row) to a value no cursor in the wild holds. Every phone's next pull of every collection is then answered `reset: true`, `resetReason: "restored"`: the phone pulls everything again, removes nothing, and uploads what the server lacks (contract: `memory/architecture.md`, task 241 entry). The settings answer carries the new `epoch` too.

The restore itself cannot do this: the epoch is rolled back with everything else. That is why the step comes AFTER the restore.

## Steps

Run from `api/` (the database name is `seasign`, from `api/wrangler.jsonc`).

1. Restore (destructive; note the "previous bookmark" it prints, which undoes it):

   ```sh
   npx wrangler d1 time-travel restore seasign --timestamp=<unix seconds or RFC 3339>
   ```

2. Apply the migrations again. If the restore point is older than a migration, its table is gone (and so is D1's own record of having applied it). Until `0009_sync_epoch` is back, every sync pull answers 503 `sync_unavailable`, which phones retry later (no data is lost).

   ```sh
   npx wrangler d1 migrations apply seasign --remote
   ```

3. Change the sync epoch. This is the step that makes phones notice:

   ```sh
   npx wrangler d1 execute seasign --remote --file scripts/sync-epoch-bump.sql
   ```

4. Check it:

   ```sh
   npx wrangler d1 execute seasign --remote --command "SELECT epoch, changed_at FROM sync_epoch"
   ```

   Expect one row with `id` 1 and `epoch` about the current time in Unix milliseconds (13 digits).

Do 2 and 3 at once after 1, with nothing in between. Between the restore and step 3 phones still pull and push. Step 3 resets every cursor given out in that window too, but it cannot undo what a phone did in the window: a phone answered `tombstones_dropped` against the restored data (its cursor's floor below the restored floor) may finish a full pull there and remove rows the restore lost before step 3 runs. The shorter the window, the less likely.

The same steps apply to any other way of putting older data back (importing an export, a new database filled from a backup): restore, migrations, step 3.

## How the value is chosen, and why it cannot collide

`scripts/sync-epoch-bump.sql` sets `epoch = max(<now in Unix ms>, <stored epoch> + 1)`, with the time from SQLite's `julianday('now')` (core SQLite, no extension). Every epoch ever given out is either 0 (no run yet; also what cursors from before task 241 count as) or the time of an earlier run of this same statement. A later run reads a later time, so its value differs from all of them, whatever point the database was restored to, even a point before an earlier run (tested: `test/sync-restore.test.ts` restores to before a run, runs it again, and every cursor from both earlier epochs is reset). The `+ 1` only matters when the stored value is ahead of the clock. A collision would need two runs and a restore within one millisecond.

Do not run the step when nothing was restored: it costs every phone one full pull of every collection, and nothing is removed, so rows deleted on one phone whose deletion another phone has not seen yet may come back.

## Also after a restore: subscriptions and AI (added by the lead after the task 241 review, 2026-11-30)

A restore rolls back more than sync. It also puts back older `entitlements` rows (a subscription that expired, was refunded or moved to 2.99 after the restore point reads as it did then) and removes the day's AI search marks. The AI gate trusts an active AI entitlement confirmed within the last hour (`api/src/lib/ai-gate.ts`), so a restore to less than an hour ago could allow AI search that should be refused (the HARD RULE: no AI on a lapsed subscription), and a second search the same day. Not built and not tested; the reviewer found it by reading. Before relying on a restore, decide with the lead whether to add a step that clears `entitlements.confirmed_at` for every row so that every AI request asks Apple again (a remote write, the user's decision).

## What is not covered

- Never skip step 3. Without it a restore is noticed only where the restored counter or floor is below a phone's cursor, and worse: a later genuine purge of old deletion records (after 90 days, or past a table's cap) is then answered `tombstones_dropped`, and phones remove the rows the restore lost (the reviewer's probe `probeStepSkippedFloorRisesLater`). Running step 3 late still saves those rows, because `restored` wins.
- Do not run step 3 while any phone runs a build from before the phone side of task 241: those builds remove rows missing from any full pull, guarded only by size. Nothing has shipped, so today this is no one.
- The window between step 1 and step 3 cannot be closed from inside the database. A sync pause switch outside D1 (a Worker variable or KV flag set before the restore and cleared after step 3) would close it; not built.
- A restore of only some tables (not a thing D1 Time Travel does) behaves like a full restore once step 3 runs.
- Deletions made between the restore point and the restore are lost with the restore; a phone that still holds the deleted row uploads it again. That is the price of "remove nothing on a restore".
