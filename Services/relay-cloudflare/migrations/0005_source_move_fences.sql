CREATE TABLE source_move_fences (
  account_id TEXT PRIMARY KEY REFERENCES accounts(id) ON DELETE RESTRICT,
  request_id TEXT NOT NULL,
  ticket_digest TEXT NOT NULL,
  authorization_digest TEXT NOT NULL,
  finish_digest TEXT NOT NULL,
  account_anchor TEXT NOT NULL,
  source_origin TEXT NOT NULL,
  source_signing_key TEXT NOT NULL,
  location_digest TEXT NOT NULL,
  authority_key TEXT NOT NULL,
  issuer_endpoint_id TEXT NOT NULL,
  membership_sequence INTEGER NOT NULL,
  membership_head TEXT NOT NULL,
  ticket_expiry INTEGER NOT NULL,
  state_revision INTEGER NOT NULL,
  pending_operations INTEGER NOT NULL
) STRICT;

CREATE TABLE source_move_aborts (
  account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
  request_id TEXT NOT NULL,
  ticket_digest TEXT NOT NULL,
  expires_at INTEGER NOT NULL,
  PRIMARY KEY (account_id, request_id)
) STRICT;

CREATE INDEX source_move_abort_expiry ON source_move_aborts(expires_at);

CREATE TRIGGER source_move_protect_state_insert BEFORE INSERT ON opaque_account_state
WHEN EXISTS(SELECT 1 FROM source_move_fences WHERE account_id = NEW.account_id)
BEGIN SELECT RAISE(ABORT, 'source account move fenced'); END;

CREATE TRIGGER source_move_protect_state_update BEFORE UPDATE ON opaque_account_state
WHEN EXISTS(SELECT 1 FROM source_move_fences WHERE account_id IN (OLD.account_id, NEW.account_id))
BEGIN SELECT RAISE(ABORT, 'source account move fenced'); END;

CREATE TRIGGER source_move_protect_state_delete BEFORE DELETE ON opaque_account_state
WHEN EXISTS(SELECT 1 FROM source_move_fences WHERE account_id = OLD.account_id)
BEGIN SELECT RAISE(ABORT, 'source account move fenced'); END;

CREATE TRIGGER source_move_protect_inbox_insert BEFORE INSERT ON pending_operations
WHEN EXISTS(SELECT 1 FROM source_move_fences WHERE account_id = NEW.account_id)
BEGIN SELECT RAISE(ABORT, 'source account move fenced'); END;

CREATE TRIGGER source_move_protect_inbox_update BEFORE UPDATE ON pending_operations
WHEN EXISTS(SELECT 1 FROM source_move_fences WHERE account_id IN (OLD.account_id, NEW.account_id))
BEGIN SELECT RAISE(ABORT, 'source account move fenced'); END;

CREATE TRIGGER source_move_protect_inbox_delete BEFORE DELETE ON pending_operations
WHEN EXISTS(SELECT 1 FROM source_move_fences WHERE account_id = OLD.account_id)
BEGIN SELECT RAISE(ABORT, 'source account move fenced'); END;
