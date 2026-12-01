CREATE TABLE IF NOT EXISTS opaque_account_state (
  account_id TEXT PRIMARY KEY REFERENCES accounts(id) ON DELETE CASCADE,
  revision INTEGER NOT NULL CHECK (revision > 0),
  ciphertext TEXT NOT NULL
) STRICT;
