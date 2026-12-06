CREATE TABLE relay_pending_lifecycle_registration (
  account_id TEXT PRIMARY KEY REFERENCES accounts(id) ON DELETE CASCADE,
  registered_at INTEGER NOT NULL,
  generation TEXT
) STRICT;

CREATE TABLE relay_backup_deletion_step_up (
  account_id TEXT PRIMARY KEY
) STRICT;

DROP TRIGGER relay_backup_write_lease_passkeys_update;

CREATE TRIGGER relay_backup_write_lease_passkeys_update BEFORE UPDATE ON passkeys
WHEN EXISTS (SELECT 1 FROM relay_backup_write_lease WHERE singleton = 1 AND expires_at > unixepoch('subsec') * 1000)
  AND NOT EXISTS (SELECT 1 FROM relay_active_deletion_permit WHERE account_id = NEW.account_id)
  AND NOT EXISTS (SELECT 1 FROM relay_backup_deletion_step_up WHERE account_id = NEW.account_id)
BEGIN
  SELECT RAISE(ABORT, 'relay_backup_write_quiesced');
END;
