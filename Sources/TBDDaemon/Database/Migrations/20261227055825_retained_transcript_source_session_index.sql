-- Index for the retained-transcript probe in
-- RemoteSessionStore.list(exitedLastSeenBefore:), which looks up
-- (provider, source_session_id) for each exited row no active lane binds.
CREATE INDEX IF NOT EXISTS idx_retained_transcript_provider_source_session
    ON retained_transcript (provider, source_session_id);
