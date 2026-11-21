CREATE TABLE IF NOT EXISTS knowledge_schema (
    singleton BOOLEAN PRIMARY KEY DEFAULT TRUE CHECK (singleton), version INTEGER NOT NULL
);
INSERT INTO knowledge_schema(singleton,version) VALUES(TRUE,1) ON CONFLICT DO NOTHING;
CREATE TABLE IF NOT EXISTS documents (
    id UUID PRIMARY KEY, original_name TEXT NOT NULL, display_name TEXT NOT NULL,
    format TEXT NOT NULL CHECK (format IN ('pdf','docx','markdown','html')),
    file_size BIGINT NOT NULL, sha256 TEXT NOT NULL,
    subject TEXT NOT NULL DEFAULT '', course TEXT NOT NULL DEFAULT '', topic TEXT NOT NULL DEFAULT '',
    status TEXT NOT NULL DEFAULT 'queued' CHECK (status IN ('queued','running','ready','failed')),
    generation INTEGER NOT NULL DEFAULT 1, active_parse_version UUID,
    quality TEXT, warnings JSONB NOT NULL DEFAULT '[]', error TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    deleted_at TIMESTAMPTZ, cleanup_pending BOOLEAN NOT NULL DEFAULT FALSE, cleanup_error TEXT
);
CREATE INDEX IF NOT EXISTS documents_list ON documents(updated_at DESC) WHERE deleted_at IS NULL;
CREATE TABLE IF NOT EXISTS ingestion_jobs (
    id UUID PRIMARY KEY, document_id UUID NOT NULL REFERENCES documents(id),
    generation INTEGER NOT NULL, attempt INTEGER NOT NULL,
    status TEXT NOT NULL, stage TEXT NOT NULL DEFAULT 'queued', error TEXT,
    owner UUID, lease_until TIMESTAMPTZ, started_at TIMESTAMPTZ, finished_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    UNIQUE(document_id,generation)
);
CREATE INDEX IF NOT EXISTS ingestion_jobs_queue ON ingestion_jobs(created_at) WHERE status='queued';
CREATE TABLE IF NOT EXISTS import_requests (
    request_id UUID PRIMARY KEY, sha256 TEXT NOT NULL, format TEXT NOT NULL,
    document_id UUID NOT NULL REFERENCES documents(id), job_id UUID NOT NULL REFERENCES ingestion_jobs(id)
);
CREATE TABLE IF NOT EXISTS document_blocks (
    id UUID PRIMARY KEY, document_id UUID NOT NULL REFERENCES documents(id), parse_version UUID NOT NULL,
    ordinal INTEGER NOT NULL, text TEXT NOT NULL, kind TEXT NOT NULL,
    heading_level INTEGER, locator JSONB NOT NULL, UNIQUE(document_id,parse_version,ordinal)
);
CREATE TABLE IF NOT EXISTS document_chunks (
    id UUID PRIMARY KEY, document_id UUID NOT NULL REFERENCES documents(id), parse_version UUID NOT NULL,
    block_id UUID NOT NULL REFERENCES document_blocks(id), start_offset INTEGER NOT NULL,
    end_offset INTEGER NOT NULL, text TEXT NOT NULL, embedding vector(512) NOT NULL,
    model_id TEXT NOT NULL, model_revision TEXT NOT NULL, dimensions INTEGER NOT NULL CHECK(dimensions=512),
    distance_metric TEXT NOT NULL CHECK(distance_metric='cosine')
);
CREATE INDEX IF NOT EXISTS chunks_document ON document_chunks(document_id,parse_version);
CREATE TABLE IF NOT EXISTS worker_runs (
    owner UUID PRIMARY KEY, started_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    heartbeat_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(), state TEXT NOT NULL
);
