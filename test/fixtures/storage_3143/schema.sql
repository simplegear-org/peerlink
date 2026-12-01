-- SPDX-License-Identifier: MPL-2.0
-- Frozen schemaVersion=2 from ac44c31, version 3.14.3+2026092202.
CREATE TABLE chat_summaries (
  peer_id TEXT NOT NULL PRIMARY KEY,
  name TEXT NOT NULL,
  unread_count INTEGER NOT NULL DEFAULT 0,
  messages_loaded INTEGER NOT NULL DEFAULT 0 CHECK (messages_loaded IN (0, 1)),
  has_more_messages INTEGER NOT NULL DEFAULT 1 CHECK (has_more_messages IN (0, 1)),
  last_message_json TEXT,
  updated_at_ms INTEGER
);
CREATE TABLE chat_messages (
  id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT,
  message_id TEXT NOT NULL,
  peer_id TEXT NOT NULL,
  timestamp_ms INTEGER NOT NULL,
  payload_json TEXT NOT NULL,
  UNIQUE (peer_id, message_id)
);
PRAGMA user_version = 2;
