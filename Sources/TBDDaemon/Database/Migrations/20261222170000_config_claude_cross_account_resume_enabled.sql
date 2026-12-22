-- Whether TBD turns off Claude Code's "This session belongs to another
-- account" dialog on every Claude session it starts
-- (docs/specs/2026-12-22-claude-account-switch-dialog-design.md). An operator
-- preference, not a soak flag: on by default, and off adds nothing. Every
-- Claude spawn path reads it when it builds the session's environment.
--
-- No DEFAULT clause, deliberately: NULL means nobody has chosen, 0 and 1 mean
-- somebody did. The shipped default lives in exactly one place:
-- Config.claudeCrossAccountResumeEnabledDefault.
ALTER TABLE config ADD COLUMN claude_cross_account_resume_enabled INTEGER;
