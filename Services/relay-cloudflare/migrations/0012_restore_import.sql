CREATE TABLE relay_restore_import (
  singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
  generation TEXT NOT NULL,
  hour INTEGER NOT NULL,
  phase TEXT NOT NULL CHECK (phase IN ('staging', 'staged', 'verified')),
  evidence_generation TEXT,
  last_verified_account TEXT,
  verify_index INTEGER,
  verify_digest TEXT
) STRICT;

CREATE TABLE relay_restore_staged_chunks (
  position INTEGER PRIMARY KEY,
  chunk_index INTEGER NOT NULL,
  chunk_digest TEXT NOT NULL,
  table_name TEXT NOT NULL,
  router_name TEXT
) STRICT;
