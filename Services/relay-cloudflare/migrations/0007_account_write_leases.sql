CREATE TABLE account_write_leases (
  account_id TEXT PRIMARY KEY REFERENCES accounts(id),
  anchor TEXT NOT NULL,
  authority_key TEXT NOT NULL,
  relay_origin TEXT NOT NULL,
  location_digest TEXT NOT NULL,
  location_sequence INTEGER NOT NULL CHECK (location_sequence >= 0),
  adoption_challenge TEXT NOT NULL,
  adopted_at INTEGER NOT NULL,
  offer_challenge TEXT,
  offer_issued_at INTEGER,
  renewal INTEGER NOT NULL DEFAULT 0 CHECK (renewal >= 0),
  offer_digest TEXT,
  expires_at INTEGER
) STRICT;

CREATE TRIGGER leased_state_insert BEFORE INSERT ON opaque_account_state
WHEN EXISTS (SELECT 1 FROM account_write_leases WHERE account_id = NEW.account_id
  AND (expires_at IS NULL OR unixepoch('subsec') * 1000 >= expires_at))
BEGIN
  SELECT RAISE(ABORT, 'relay_write_lease_required');
END;

CREATE TRIGGER leased_state_update BEFORE UPDATE ON opaque_account_state
WHEN EXISTS (SELECT 1 FROM account_write_leases WHERE account_id IN (OLD.account_id, NEW.account_id)
  AND (expires_at IS NULL OR unixepoch('subsec') * 1000 >= expires_at))
BEGIN
  SELECT RAISE(ABORT, 'relay_write_lease_required');
END;

CREATE TRIGGER leased_inbox_insert BEFORE INSERT ON pending_operations
WHEN EXISTS (SELECT 1 FROM account_write_leases WHERE account_id = NEW.account_id
  AND (expires_at IS NULL OR unixepoch('subsec') * 1000 >= expires_at))
BEGIN
  SELECT RAISE(ABORT, 'relay_write_lease_required');
END;

CREATE TRIGGER leased_state_delete BEFORE DELETE ON opaque_account_state
WHEN EXISTS (SELECT 1 FROM account_write_leases WHERE account_id = OLD.account_id
  AND (expires_at IS NULL OR unixepoch('subsec') * 1000 >= expires_at))
BEGIN
  SELECT RAISE(ABORT, 'relay_write_lease_required');
END;

CREATE TRIGGER leased_inbox_update BEFORE UPDATE ON pending_operations
WHEN EXISTS (SELECT 1 FROM account_write_leases WHERE account_id IN (OLD.account_id, NEW.account_id)
  AND (expires_at IS NULL OR unixepoch('subsec') * 1000 >= expires_at))
BEGIN
  SELECT RAISE(ABORT, 'relay_write_lease_required');
END;

CREATE TRIGGER leased_inbox_delete BEFORE DELETE ON pending_operations
WHEN OLD.expires_at > unixepoch('subsec') * 1000
  AND EXISTS (SELECT 1 FROM account_write_leases WHERE account_id = OLD.account_id
    AND (expires_at IS NULL OR unixepoch('subsec') * 1000 >= expires_at))
BEGIN
  SELECT RAISE(ABORT, 'relay_write_lease_required');
END;
