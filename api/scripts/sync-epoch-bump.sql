-- Sync epoch bump (task 241). Run ONLY as the step of the restore runbook,
-- memory/notes/sync-restore-runbook.md, right AFTER the database has been
-- restored to an earlier point (D1 Time Travel, an import, a new database)
-- and its migrations applied:
--
--   npx wrangler d1 execute seasign --remote --file scripts/sync-epoch-bump.sql
--
-- It sets the one sync epoch to the current time in Unix milliseconds, or
-- to one more than the stored value if that is later. Every cursor a phone
-- holds carries the epoch it was given under; once this has run, none of
-- them matches, so every phone's next pull is answered `reset` with the
-- reason `restored`, and the phone removes nothing and uploads its rows
-- again. The restore itself rolls this row back with everything else, so
-- without this step the phones are not told.
--
-- Why the time: every epoch given out before was set by an earlier run of
-- this statement, at an earlier time (or is 0, the value before any run),
-- so the current time in milliseconds differs from all of them, whatever
-- point the database was restored to; the "+ 1" only matters for a clock
-- behind the stored value. julianday() is core SQLite (no extension), so
-- the same text runs in D1 and in the tests (test/sync-restore.test.ts),
-- which run this very file.
INSERT INTO sync_epoch (id, epoch, changed_at)
VALUES (1, CAST(round((julianday('now') - 2440587.5) * 86400000) AS INTEGER), CAST(round((julianday('now') - 2440587.5) * 86400000) AS INTEGER))
ON CONFLICT (id) DO UPDATE SET epoch = max(excluded.epoch, sync_epoch.epoch + 1), changed_at = excluded.changed_at;
