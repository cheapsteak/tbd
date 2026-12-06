-- Index for the retained-transcript lookup in the aged-out remote session
-- filter (RemoteSessionStore.list(exitedLastSeenBefore:)), which runs a
-- NOT EXISTS probe on (provider, source_session_id) once per exited row.
CREATE INDEX IF NOT EXISTS idx_retained_transcript_provider_source_session
    ON retained_transcript (provider, source_session_id);
