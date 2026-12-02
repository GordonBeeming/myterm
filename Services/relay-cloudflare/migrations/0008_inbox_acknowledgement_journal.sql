CREATE TABLE inbox_acknowledgements (
  account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE RESTRICT,
  issuer_id TEXT NOT NULL,
  operation_id TEXT NOT NULL,
  target_id TEXT NOT NULL,
  expires_at INTEGER NOT NULL,
  PRIMARY KEY (account_id, issuer_id, operation_id)
) STRICT;

CREATE TRIGGER inbox_acknowledgement_requires_active_lease BEFORE INSERT ON inbox_acknowledgements
WHEN NOT EXISTS (
  SELECT 1 FROM account_write_leases lease WHERE lease.account_id = NEW.account_id
    AND unixepoch('subsec') * 1000 < lease.expires_at
) OR EXISTS (
  SELECT 1 FROM source_move_fences WHERE account_id = NEW.account_id
) OR EXISTS (
  SELECT 1 FROM destination_move_installations WHERE account_id = NEW.account_id AND sealed = 1
)
BEGIN
  SELECT RAISE(ABORT, 'relay_write_lease_required');
END;

CREATE TRIGGER inbox_acknowledgement_requires_pending BEFORE INSERT ON inbox_acknowledgements
WHEN NOT EXISTS (
  SELECT 1 FROM pending_operations
  WHERE account_id = NEW.account_id AND issuer_id = NEW.issuer_id AND operation_id = NEW.operation_id
    AND target_id = NEW.target_id AND expires_at = NEW.expires_at AND expires_at > unixepoch('subsec') * 1000
)
BEGIN
  SELECT RAISE(ABORT, 'pending_operation_unavailable');
END;

CREATE TRIGGER inbox_acknowledgement_removes_pending AFTER INSERT ON inbox_acknowledgements
BEGIN
  DELETE FROM pending_operations
  WHERE account_id = NEW.account_id AND issuer_id = NEW.issuer_id AND operation_id = NEW.operation_id
    AND target_id = NEW.target_id AND expires_at = NEW.expires_at;
END;

CREATE TRIGGER inbox_acknowledgement_is_immutable BEFORE UPDATE ON inbox_acknowledgements
BEGIN
  SELECT RAISE(ABORT, 'inbox_acknowledgement_immutable');
END;

CREATE TRIGGER inbox_acknowledgement_is_retained BEFORE DELETE ON inbox_acknowledgements
BEGIN
  SELECT RAISE(ABORT, 'inbox_acknowledgement_immutable');
END;
