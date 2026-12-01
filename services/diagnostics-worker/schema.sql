-- 使能诊断记录的接收端（ADR-0011）：Cloudflare D1，SQLite。
-- 建库：wrangler d1 execute matchsticks-diagnostics --remote --file=schema.sql
-- 幂等：全部 IF NOT EXISTS，可重复执行。

CREATE TABLE IF NOT EXISTS sessions (
  id              TEXT PRIMARY KEY,            -- 客户端生成的会话 id；重复上传按主键去重
  received_at     INTEGER NOT NULL,            -- Unix 毫秒
  team            INTEGER NOT NULL,
  app_version     TEXT NOT NULL,
  build           TEXT NOT NULL DEFAULT '',
  os_version      TEXT NOT NULL DEFAULT '',
  protocol        TEXT NOT NULL,
  simulator       INTEGER NOT NULL DEFAULT 0,
  practice        INTEGER NOT NULL DEFAULT 0,
  end_reason      TEXT NOT NULL,
  started_at      INTEGER NOT NULL,
  enabled_ms      INTEGER NOT NULL DEFAULT 0,
  reconnect_ms    INTEGER NOT NULL DEFAULT -1,
  label           TEXT NOT NULL,               -- ok / suspect / problem
  reasons         TEXT NOT NULL,               -- JSON 数组
  attribution     TEXT NOT NULL,               -- JSON 数组
  manifest        TEXT NOT NULL,               -- 上传附带的清单 JSON
  log             BLOB NOT NULL,               -- .mssession 的 gzip；过期后置空、行保留
  review_verdict  TEXT,                        -- confirmed / false_alarm / follow_up
  review_note     TEXT,
  reviewed_at     INTEGER
);

CREATE INDEX IF NOT EXISTS sessions_received ON sessions(received_at DESC);
CREATE INDEX IF NOT EXISTS sessions_label ON sessions(label, received_at DESC);
CREATE INDEX IF NOT EXISTS sessions_team ON sessions(team, received_at DESC);

-- 每个来源每天的上传数；来源是「日期 + IP」的 SHA-256，跨天不可关联
CREATE TABLE IF NOT EXISTS uploads_by_day (
  day    TEXT NOT NULL,
  source TEXT NOT NULL,
  count  INTEGER NOT NULL,
  PRIMARY KEY (day, source)
);

CREATE TABLE IF NOT EXISTS meta (
  key   TEXT PRIMARY KEY,
  value TEXT NOT NULL
);
