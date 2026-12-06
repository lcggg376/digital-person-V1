CREATE TABLE IF NOT EXISTS memory_activation (
    singleton BOOLEAN PRIMARY KEY DEFAULT TRUE CHECK (singleton),
    enabled_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp()
);
INSERT INTO memory_activation(singleton) VALUES (TRUE) ON CONFLICT DO NOTHING;
ALTER TABLE memory_activation ADD COLUMN IF NOT EXISTS reset_at TIMESTAMPTZ;

CREATE TABLE IF NOT EXISTS memory_inputs (
    user_id TEXT NOT NULL,
    record_id UUID NOT NULL,
    turn_id TEXT NOT NULL,
    expression TEXT NOT NULL,
    delivered_at TIMESTAMPTZ NOT NULL,
    PRIMARY KEY (user_id,record_id,turn_id)
);

CREATE TABLE IF NOT EXISTS memory_jobs (
    user_id TEXT NOT NULL,
    record_id UUID NOT NULL,
    completed_at TIMESTAMPTZ NOT NULL,
    status TEXT NOT NULL DEFAULT 'queued' CHECK (status IN ('queued','working','done','failed','cancelled')),
    attempts SMALLINT NOT NULL DEFAULT 0,
    claim UUID,
    lease_until TIMESTAMPTZ,
    ready_at TIMESTAMPTZ NOT NULL,
    PRIMARY KEY (user_id,record_id)
);
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = 'memory_jobs'::regclass
        AND conname = 'memory_jobs_status_check' AND pg_get_constraintdef(oid) NOT LIKE '%cancelled%') THEN
        ALTER TABLE memory_jobs DROP CONSTRAINT memory_jobs_status_check;
        ALTER TABLE memory_jobs ADD CONSTRAINT memory_jobs_status_check
            CHECK (status IN ('queued','working','done','failed','cancelled'));
    END IF;
END $$;
CREATE INDEX IF NOT EXISTS memory_jobs_ready ON memory_jobs(ready_at)
    WHERE status IN ('queued','working');

CREATE TABLE IF NOT EXISTS memory_items (
    id UUID PRIMARY KEY,
    user_id TEXT NOT NULL,
    record_id UUID NOT NULL,
    source_id TEXT NOT NULL,
    kind TEXT NOT NULL CHECK (kind IN ('quote','preference','feeling')),
    body TEXT NOT NULL,
    summarized BOOLEAN NOT NULL,
    scope TEXT NOT NULL,
    preference_key TEXT NOT NULL,
    superseded BOOLEAN NOT NULL DEFAULT FALSE,
    fingerprint TEXT NOT NULL,
    search_terms TSVECTOR NOT NULL,
    recorded_at TIMESTAMPTZ NOT NULL,
    anchor_at TIMESTAMPTZ NOT NULL,
    half_life_days DOUBLE PRECISION NOT NULL DEFAULT 14 CHECK (half_life_days BETWEEN 7 AND 21),
    UNIQUE (user_id,kind,scope,fingerprint)
);
CREATE INDEX IF NOT EXISTS memory_items_by_user ON memory_items(user_id);
CREATE INDEX IF NOT EXISTS memory_items_terms ON memory_items USING GIN(search_terms);

CREATE TABLE IF NOT EXISTS memory_deliveries (
    user_id TEXT NOT NULL,
    delivery_id TEXT NOT NULL,
    memory_id UUID NOT NULL REFERENCES memory_items(id),
    delivered_at TIMESTAMPTZ NOT NULL,
    PRIMARY KEY (user_id,delivery_id,memory_id)
);

CREATE TABLE IF NOT EXISTS pending_explicit_recalls (
    user_id TEXT NOT NULL,
    receipt_id UUID NOT NULL,
    memory_id UUID NOT NULL REFERENCES memory_items(id),
    created_at TIMESTAMPTZ NOT NULL,
    PRIMARY KEY (user_id, receipt_id)
);
