CREATE TABLE destination_move_installations (
  account_id TEXT PRIMARY KEY REFERENCES accounts(id) ON DELETE RESTRICT,
  commit_digest TEXT NOT NULL,
  snapshot_digest TEXT NOT NULL,
  install_nonce TEXT NOT NULL,
  state_revision INTEGER NOT NULL,
  pending_operations INTEGER NOT NULL,
  sealed INTEGER NOT NULL CHECK (sealed IN (0, 1))
) STRICT;

CREATE TRIGGER destination_move_protect_state_insert BEFORE INSERT ON opaque_account_state
WHEN EXISTS(SELECT 1 FROM destination_move_installations WHERE account_id = NEW.account_id AND sealed = 1)
BEGIN SELECT RAISE(ABORT, 'destination account move sealed'); END;

CREATE TRIGGER destination_move_protect_state_update BEFORE UPDATE ON opaque_account_state
WHEN EXISTS(SELECT 1 FROM destination_move_installations WHERE account_id IN (OLD.account_id, NEW.account_id) AND sealed = 1)
BEGIN SELECT RAISE(ABORT, 'destination account move sealed'); END;

CREATE TRIGGER destination_move_protect_state_delete BEFORE DELETE ON opaque_account_state
WHEN EXISTS(SELECT 1 FROM destination_move_installations WHERE account_id = OLD.account_id AND sealed = 1)
BEGIN SELECT RAISE(ABORT, 'destination account move sealed'); END;

CREATE TRIGGER destination_move_protect_inbox_insert BEFORE INSERT ON pending_operations
WHEN EXISTS(SELECT 1 FROM destination_move_installations WHERE account_id = NEW.account_id AND sealed = 1)
BEGIN SELECT RAISE(ABORT, 'destination account move sealed'); END;

CREATE TRIGGER destination_move_protect_inbox_update BEFORE UPDATE ON pending_operations
WHEN EXISTS(SELECT 1 FROM destination_move_installations WHERE account_id IN (OLD.account_id, NEW.account_id) AND sealed = 1)
BEGIN SELECT RAISE(ABORT, 'destination account move sealed'); END;

CREATE TRIGGER destination_move_protect_inbox_delete BEFORE DELETE ON pending_operations
WHEN EXISTS(SELECT 1 FROM destination_move_installations WHERE account_id = OLD.account_id AND sealed = 1)
BEGIN SELECT RAISE(ABORT, 'destination account move sealed'); END;
