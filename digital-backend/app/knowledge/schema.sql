CREATE TABLE IF NOT EXISTS knowledge_schema (
    singleton BOOLEAN PRIMARY KEY DEFAULT TRUE CHECK (singleton), version INTEGER NOT NULL
);
INSERT INTO knowledge_schema(singleton,version) VALUES(TRUE,1) ON CONFLICT DO NOTHING;
CREATE TABLE IF NOT EXISTS runtime_turn_diagnostics (
    turn_id UUID PRIMARY KEY, operation_id UUID, conversation_id UUID,
    mode TEXT NOT NULL CHECK (mode IN ('material', 'study')),
    started_at TIMESTAMPTZ NOT NULL, status TEXT NOT NULL, elapsed_ms INTEGER NOT NULL,
    steps JSONB NOT NULL, tool_calls INTEGER NOT NULL, tool_finished INTEGER NOT NULL,
    tool_failures INTEGER NOT NULL, model_calls INTEGER NOT NULL, usage_calls INTEGER NOT NULL,
    input_tokens BIGINT NOT NULL, output_tokens BIGINT NOT NULL
);
CREATE INDEX IF NOT EXISTS runtime_turn_diagnostics_recent
    ON runtime_turn_diagnostics(started_at DESC, turn_id);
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
ALTER TABLE documents ADD COLUMN IF NOT EXISTS tags TEXT[] NOT NULL DEFAULT '{}';
ALTER TABLE documents ADD COLUMN IF NOT EXISTS learning_status TEXT NOT NULL DEFAULT 'not_started'
    CHECK (learning_status IN ('not_started','in_progress','completed'));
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
ALTER TABLE ingestion_jobs ADD COLUMN IF NOT EXISTS stage_started_at TIMESTAMPTZ;
ALTER TABLE ingestion_jobs ADD COLUMN IF NOT EXISTS stage_ms JSONB NOT NULL DEFAULT '{}';
ALTER TABLE ingestion_jobs ADD COLUMN IF NOT EXISTS block_count INTEGER;
ALTER TABLE ingestion_jobs ADD COLUMN IF NOT EXISTS chunk_count INTEGER;
ALTER TABLE ingestion_jobs ADD COLUMN IF NOT EXISTS warning_count INTEGER;
ALTER TABLE ingestion_jobs ADD COLUMN IF NOT EXISTS warnings JSONB NOT NULL DEFAULT '[]';
ALTER TABLE ingestion_jobs ADD COLUMN IF NOT EXISTS diagnostic_code TEXT;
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
ALTER TABLE document_chunks ADD COLUMN IF NOT EXISTS token_count INTEGER;
CREATE TABLE IF NOT EXISTS document_chunk_sources (
    chunk_id UUID NOT NULL REFERENCES document_chunks(id) ON DELETE CASCADE,
    block_id UUID NOT NULL REFERENCES document_blocks(id),
    start_offset INTEGER NOT NULL, end_offset INTEGER NOT NULL,
    chunk_start INTEGER NOT NULL, chunk_end INTEGER NOT NULL, ordinal INTEGER NOT NULL,
    PRIMARY KEY(chunk_id,ordinal)
);
CREATE INDEX IF NOT EXISTS chunk_sources_block ON document_chunk_sources(block_id);
INSERT INTO document_chunk_sources(chunk_id,block_id,start_offset,end_offset,chunk_start,chunk_end,ordinal)
SELECT c.id,c.block_id,c.start_offset,c.end_offset,0,char_length(c.text),0
FROM document_chunks c WHERE NOT EXISTS
    (SELECT 1 FROM document_chunk_sources s WHERE s.chunk_id=c.id);
CREATE TABLE IF NOT EXISTS document_chunk_terms (
    chunk_id UUID NOT NULL REFERENCES document_chunks(id) ON DELETE CASCADE,
    term TEXT NOT NULL, frequency INTEGER NOT NULL CHECK(frequency>0),
    PRIMARY KEY(chunk_id,term)
);
CREATE INDEX IF NOT EXISTS chunk_terms_term ON document_chunk_terms(term,chunk_id);
CREATE TABLE IF NOT EXISTS worker_runs (
    owner UUID PRIMARY KEY, started_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    heartbeat_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(), state TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS organization_jobs (
    id UUID PRIMARY KEY, document_id UUID NOT NULL REFERENCES documents(id),
    parse_version UUID NOT NULL, chapter_id UUID,
    status TEXT NOT NULL DEFAULT 'queued'
        CHECK (status IN ('queued','running','succeeded','failed','stopped')),
    owner UUID, lease_until TIMESTAMPTZ, message TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp()
);
DO $$
BEGIN
    IF EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conrelid='organization_jobs'::regclass AND conname='organization_jobs_status_check'
        AND position('stopped' IN pg_get_constraintdef(oid))=0
    ) THEN
        ALTER TABLE organization_jobs DROP CONSTRAINT organization_jobs_status_check,
            ADD CONSTRAINT organization_jobs_status_check
                CHECK (status IN ('queued','running','succeeded','failed','stopped'));
    END IF;
END $$;
ALTER TABLE organization_jobs ADD COLUMN IF NOT EXISTS verified_count INTEGER;
ALTER TABLE organization_jobs ADD COLUMN IF NOT EXISTS candidate_count INTEGER;
ALTER TABLE organization_jobs ADD COLUMN IF NOT EXISTS total_batches INTEGER;
ALTER TABLE organization_jobs ADD COLUMN IF NOT EXISTS batches JSONB NOT NULL DEFAULT '[]';
ALTER TABLE organization_jobs ADD COLUMN IF NOT EXISTS result_suggestions JSONB;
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
ALTER TABLE organization_suggestions ADD COLUMN IF NOT EXISTS verification_status TEXT NOT NULL DEFAULT 'legacy';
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
CREATE TABLE IF NOT EXISTS learning_records (
    id UUID PRIMARY KEY,
    document_id UUID REFERENCES documents(id),
    chapter_id UUID,
    parse_version UUID,
    document_name TEXT,
    chapter_name TEXT,
    status TEXT NOT NULL CHECK (status IN ('active','superseded','finished','deleted')),
    revision INTEGER NOT NULL DEFAULT 0 CHECK (revision >= 0),
    state JSONB NOT NULL CHECK (jsonb_typeof(state)='object'),
    created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    CHECK (
        (status='deleted' AND document_id IS NULL AND chapter_id IS NULL
         AND parse_version IS NULL AND document_name IS NULL AND chapter_name IS NULL
         AND state='{}'::jsonb)
        OR (status<>'deleted' AND document_id IS NOT NULL AND parse_version IS NOT NULL
            AND document_name IS NOT NULL AND (chapter_id IS NULL)=(chapter_name IS NULL))
    )
);
ALTER TABLE learning_records ADD COLUMN IF NOT EXISTS workflow TEXT NOT NULL DEFAULT 'guided'
    CHECK (workflow IN ('guided','whole_document'));
ALTER TABLE learning_records ADD COLUMN IF NOT EXISTS rules_version TEXT NOT NULL DEFAULT '1'
    CHECK (rules_version IN ('1','2.8'));
CREATE UNIQUE INDEX IF NOT EXISTS learning_active_legacy_document_rules
    ON learning_records(document_id,workflow,rules_version)
    WHERE status='active' AND chapter_id IS NULL AND rules_version='1';
DROP INDEX IF EXISTS learning_active_document_rules;
DROP INDEX IF EXISTS learning_active_document_workflow;
DROP INDEX IF EXISTS learning_active_document;
CREATE UNIQUE INDEX IF NOT EXISTS learning_active_chapter
    ON learning_records(document_id,chapter_id) WHERE status='active' AND chapter_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS learning_history
    ON learning_records(created_at DESC,id DESC) WHERE status<>'deleted';
CREATE INDEX IF NOT EXISTS learning_history_by_object
    ON learning_records(document_id,chapter_id,created_at DESC,id DESC) WHERE status<>'deleted';
CREATE TABLE IF NOT EXISTS learning_operations (
    record_id UUID NOT NULL REFERENCES learning_records(id),
    operation_id UUID NOT NULL,
    PRIMARY KEY (record_id,operation_id)
);
ALTER TABLE learning_operations ADD COLUMN IF NOT EXISTS request_hash TEXT;

CREATE TABLE IF NOT EXISTS learning_openings (
    id UUID PRIMARY KEY,
    record_id UUID NOT NULL UNIQUE REFERENCES learning_records(id),
    selected_date DATE NOT NULL,
    daily_material TEXT NOT NULL,
    personalization TEXT NOT NULL,
    memory_ids UUID[] NOT NULL,
    confirmed_at TIMESTAMPTZ
);

CREATE TABLE IF NOT EXISTS learning_topics (
    id UUID PRIMARY KEY,
    document_id UUID NOT NULL REFERENCES documents(id),
    name TEXT NOT NULL CHECK (char_length(btrim(name)) BETWEEN 1 AND 120),
    enabled BOOLEAN NOT NULL DEFAULT TRUE
);
CREATE INDEX IF NOT EXISTS learning_topics_by_document ON learning_topics(document_id,id);

CREATE TABLE IF NOT EXISTS learning_mastery (
    document_id UUID PRIMARY KEY REFERENCES documents(id),
    mark TEXT NOT NULL CHECK (mark IN ('已掌握','部分掌握','未掌握'))
);
