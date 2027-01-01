-- Synthetic Hermes history, read as of 2026-07-15T11:30:00Z (1784115000), a Wednesday.
CREATE TABLE sessions (
    id TEXT PRIMARY KEY,
    model TEXT,
    started_at REAL NOT NULL,
    ended_at REAL,
    input_tokens INTEGER DEFAULT 0,
    output_tokens INTEGER DEFAULT 0,
    cache_read_tokens INTEGER DEFAULT 0,
    cache_write_tokens INTEGER DEFAULT 0,
    reasoning_tokens INTEGER DEFAULT 0,
    api_call_count INTEGER DEFAULT 0,
    estimated_cost_usd REAL DEFAULT 0,
    billing_provider TEXT,
    billing_base_url TEXT
);
CREATE TABLE session_model_usage (
    session_id TEXT NOT NULL,
    model TEXT NOT NULL,
    input_tokens INTEGER DEFAULT 0,
    output_tokens INTEGER DEFAULT 0,
    cache_read_tokens INTEGER DEFAULT 0,
    cache_write_tokens INTEGER DEFAULT 0,
    reasoning_tokens INTEGER DEFAULT 0,
    estimated_cost_usd REAL DEFAULT 0
);
INSERT INTO sessions
    (id, model, started_at, ended_at, input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, api_call_count, estimated_cost_usd, billing_provider)
VALUES
    ('today',    'example/large', 1784114400, 1784114700, 1000, 200, 8000, 100, 12, 0.5,  'example'),
    -- Still running, so its day, week and month are partial.
    ('running',  'example/small', 1784026800, NULL,        500, 100,    0,   0,  3, 0.25, 'example'),
    ('month',    'example/large', 1783076400, 1783076700, 2000, 400,    0,   0,  4, 1.0,  'example'),
    -- No recorded cost, so the day has tokens and no dollars.
    ('unpriced', 'example/small', 1781953200, 1781953500, 2500, 500,    0,   0,  5, 0,    'example'),
    -- Billed through OpenCode, so it belongs to the OpenCode card.
    ('gateway',  'example/large', 1784113800, 1784114100,  700,  77,    0,   0,  1, 9.0,  'opencode-go');
INSERT INTO session_model_usage
    (session_id, model, input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, estimated_cost_usd)
SELECT id, model, input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, estimated_cost_usd FROM sessions;
-- Reasoning is included in output_tokens, so these counters must not change the expected totals.
UPDATE sessions SET reasoning_tokens = 50 WHERE id = 'today';
UPDATE session_model_usage SET reasoning_tokens = 50 WHERE session_id = 'today';
