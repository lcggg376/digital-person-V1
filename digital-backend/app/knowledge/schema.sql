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
CREATE TABLE IF NOT EXISTS organization_jobs (
    id UUID PRIMARY KEY, document_id UUID NOT NULL REFERENCES documents(id),
    parse_version UUID NOT NULL, chapter_id UUID,
    status TEXT NOT NULL DEFAULT 'queued' CHECK (status IN ('queued','running','succeeded','failed')),
    owner UUID, lease_until TIMESTAMPTZ, message TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX IF NOT EXISTS organization_jobs_queue
    ON organization_jobs(created_at) WHERE status='queued';
CREATE INDEX IF NOT EXISTS organization_jobs_document
    ON organization_jobs(document_id,created_at DESC);
CREATE TABLE IF NOT EXISTS organization_suggestions (
    id UUID PRIMARY KEY, document_id UUID NOT NULL REFERENCES documents(id),
    parse_version UUID NOT NULL, fingerprint TEXT NOT NULL, chapter_id UUID,
    kind TEXT NOT NULL CHECK (kind IN ('chapter','summary','point','relation','classification')),
    title TEXT NOT NULL, body TEXT NOT NULL, classification JSONB, relation JSONB,
    sources JSONB NOT NULL, personal_note TEXT NOT NULL DEFAULT '',
    status TEXT NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','accepted','rejected')),
    created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    UNIQUE (document_id,fingerprint)
);
ALTER TABLE organization_suggestions ADD COLUMN IF NOT EXISTS reviewed_chapter_ids UUID[];
CREATE TABLE IF NOT EXISTS organization_scope_suggestions (
    document_id UUID NOT NULL REFERENCES documents(id), chapter_key TEXT NOT NULL,
    suggestion_id UUID NOT NULL REFERENCES organization_suggestions(id) ON DELETE CASCADE,
    PRIMARY KEY (document_id,chapter_key,suggestion_id)
);
ALTER TABLE organization_scope_suggestions ADD COLUMN IF NOT EXISTS chapter_ids UUID[];
CREATE INDEX IF NOT EXISTS organization_suggestion_scopes
    ON organization_scope_suggestions(suggestion_id);
-- Legacy rows only stored one chapter on the suggestion. Chapter jobs also
-- recorded their original chapter on the scope, which recovers shared links.
UPDATE organization_scope_suggestions p SET chapter_ids=array_remove(
    ARRAY[COALESCE(NULLIF(p.chapter_key, '')::uuid, s.chapter_id)], NULL
)
FROM organization_suggestions s WHERE s.id=p.suggestion_id AND p.chapter_ids IS NULL;
UPDATE organization_suggestions s SET reviewed_chapter_ids=ARRAY(
    SELECT DISTINCT c.id FROM (
        SELECT s.chapter_id AS id
        UNION ALL
        SELECT unnest(p.chapter_ids) FROM organization_scope_suggestions p WHERE p.suggestion_id=s.id
    ) c WHERE c.id IS NOT NULL ORDER BY c.id
)
WHERE s.status='accepted' AND s.reviewed_chapter_ids IS NULL;
