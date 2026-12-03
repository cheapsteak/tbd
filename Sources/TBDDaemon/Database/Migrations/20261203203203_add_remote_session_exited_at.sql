-- When TBD first saw a remote session in process state `exited`. The upsert
-- that records each sighting stamps it on the first exited sighting and clears
-- it on a sighting in any other state; OrphanGC's remote-session leg dismisses
-- a still-listed row once it has been reported exited for 7 days
-- (docs/specs/2026-12-03-remote-session-auto-clear-design.md).
--
-- No DEFAULT clause: a row already exited when this runs reads NULL until its
-- next sighting stamps it, so its 7 days start at the upgrade.
ALTER TABLE remote_session ADD COLUMN exitedAt DATETIME;
