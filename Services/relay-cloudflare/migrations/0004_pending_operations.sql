CREATE TABLE IF NOT EXISTS pending_operations (
  account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
  issuer_id TEXT NOT NULL,
  operation_id TEXT NOT NULL,
  target_id TEXT NOT NULL,
  expires_at INTEGER NOT NULL,
  ciphertext TEXT NOT NULL,
  PRIMARY KEY (account_id, issuer_id, operation_id)
) STRICT;

CREATE INDEX IF NOT EXISTS pending_operation_inbox ON pending_operations(account_id, target_id, issuer_id, operation_id);

CREATE INDEX IF NOT EXISTS pending_operation_expiry ON pending_operations(expires_at);
