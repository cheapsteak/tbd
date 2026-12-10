-- Whether TBD launches Claude with --dangerously-skip-permissions
-- (docs/specs/2026-12-09-claude-skip-permissions-toggle-design.md). Every
-- Claude spawn path reads it when it builds the command.
--
-- No DEFAULT clause, deliberately: NULL means nobody has chosen, 0 and 1 mean
-- somebody did. The shipped default lives in exactly one place:
-- Config.claudeSkipPermissionsEnabledDefault.
ALTER TABLE config ADD COLUMN claude_skip_permissions_enabled INTEGER;
