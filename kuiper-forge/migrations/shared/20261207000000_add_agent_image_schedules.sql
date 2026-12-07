-- per-agent image update schedule (#47). one row per agent that has one; agents without a row only update on
-- "Update now". timestamps are fixed-width RFC 3339 text so comparing them as text compares times
CREATE TABLE IF NOT EXISTS agent_image_schedules (
    agent_id TEXT PRIMARY KEY NOT NULL,
    enabled INTEGER NOT NULL DEFAULT 1,
    interval_hours INTEGER NOT NULL DEFAULT 24,
    last_run_at TEXT,
    next_run_at TEXT
);

CREATE INDEX IF NOT EXISTS idx_agent_image_schedules_next_run ON agent_image_schedules(next_run_at);
