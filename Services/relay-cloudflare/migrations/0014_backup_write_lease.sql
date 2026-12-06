CREATE TABLE relay_backup_write_lease (
  singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
  owner TEXT NOT NULL,
  expires_at INTEGER NOT NULL
) STRICT;

CREATE TRIGGER relay_backup_write_lease_accounts_insert BEFORE INSERT ON accounts
WHEN EXISTS (SELECT 1 FROM relay_backup_write_lease WHERE singleton = 1 AND expires_at > unixepoch('subsec') * 1000)
  AND NOT EXISTS (SELECT 1 FROM relay_active_deletion_permit WHERE account_id = NEW.id)
BEGIN
  SELECT RAISE(ABORT, 'relay_backup_write_quiesced');
END;

CREATE TRIGGER relay_backup_write_lease_accounts_update BEFORE UPDATE ON accounts
WHEN EXISTS (SELECT 1 FROM relay_backup_write_lease WHERE singleton = 1 AND expires_at > unixepoch('subsec') * 1000)
  AND NOT EXISTS (SELECT 1 FROM relay_active_deletion_permit WHERE account_id = NEW.id)
BEGIN
  SELECT RAISE(ABORT, 'relay_backup_write_quiesced');
END;

CREATE TRIGGER relay_backup_write_lease_accounts_delete BEFORE DELETE ON accounts
WHEN EXISTS (SELECT 1 FROM relay_backup_write_lease WHERE singleton = 1 AND expires_at > unixepoch('subsec') * 1000)
  AND NOT EXISTS (SELECT 1 FROM relay_active_deletion_permit WHERE account_id = OLD.id)
BEGIN
  SELECT RAISE(ABORT, 'relay_backup_write_quiesced');
END;

CREATE TRIGGER relay_backup_write_lease_passkeys_insert BEFORE INSERT ON passkeys
WHEN EXISTS (SELECT 1 FROM relay_backup_write_lease WHERE singleton = 1 AND expires_at > unixepoch('subsec') * 1000)
  AND NOT EXISTS (SELECT 1 FROM relay_active_deletion_permit WHERE account_id = NEW.account_id)
BEGIN
  SELECT RAISE(ABORT, 'relay_backup_write_quiesced');
END;

CREATE TRIGGER relay_backup_write_lease_passkeys_update BEFORE UPDATE ON passkeys
WHEN EXISTS (SELECT 1 FROM relay_backup_write_lease WHERE singleton = 1 AND expires_at > unixepoch('subsec') * 1000)
  AND NOT EXISTS (SELECT 1 FROM relay_active_deletion_permit WHERE account_id = NEW.account_id)
BEGIN
  SELECT RAISE(ABORT, 'relay_backup_write_quiesced');
END;

CREATE TRIGGER relay_backup_write_lease_passkeys_delete BEFORE DELETE ON passkeys
WHEN EXISTS (SELECT 1 FROM relay_backup_write_lease WHERE singleton = 1 AND expires_at > unixepoch('subsec') * 1000)
  AND NOT EXISTS (SELECT 1 FROM relay_active_deletion_permit WHERE account_id = OLD.account_id)
BEGIN
  SELECT RAISE(ABORT, 'relay_backup_write_quiesced');
END;

CREATE TRIGGER relay_backup_write_lease_login_sessions_insert BEFORE INSERT ON login_sessions
WHEN EXISTS (SELECT 1 FROM relay_backup_write_lease WHERE singleton = 1 AND expires_at > unixepoch('subsec') * 1000)
  AND NOT EXISTS (SELECT 1 FROM relay_active_deletion_permit WHERE account_id = NEW.account_id)
BEGIN
  SELECT RAISE(ABORT, 'relay_backup_write_quiesced');
END;

CREATE TRIGGER relay_backup_write_lease_login_sessions_update BEFORE UPDATE ON login_sessions
WHEN EXISTS (SELECT 1 FROM relay_backup_write_lease WHERE singleton = 1 AND expires_at > unixepoch('subsec') * 1000)
  AND NOT EXISTS (SELECT 1 FROM relay_active_deletion_permit WHERE account_id = NEW.account_id)
BEGIN
  SELECT RAISE(ABORT, 'relay_backup_write_quiesced');
END;

CREATE TRIGGER relay_backup_write_lease_login_sessions_delete BEFORE DELETE ON login_sessions
WHEN EXISTS (SELECT 1 FROM relay_backup_write_lease WHERE singleton = 1 AND expires_at > unixepoch('subsec') * 1000)
  AND NOT EXISTS (SELECT 1 FROM relay_active_deletion_permit WHERE account_id = OLD.account_id)
BEGIN
  SELECT RAISE(ABORT, 'relay_backup_write_quiesced');
END;

CREATE TRIGGER relay_backup_write_lease_registration_invitations_insert BEFORE INSERT ON registration_invitations
WHEN EXISTS (SELECT 1 FROM relay_backup_write_lease WHERE singleton = 1 AND expires_at > unixepoch('subsec') * 1000)
BEGIN
  SELECT RAISE(ABORT, 'relay_backup_write_quiesced');
END;

CREATE TRIGGER relay_backup_write_lease_registration_invitations_update BEFORE UPDATE ON registration_invitations
WHEN EXISTS (SELECT 1 FROM relay_backup_write_lease WHERE singleton = 1 AND expires_at > unixepoch('subsec') * 1000)
BEGIN
  SELECT RAISE(ABORT, 'relay_backup_write_quiesced');
END;

CREATE TRIGGER relay_backup_write_lease_registration_invitations_delete BEFORE DELETE ON registration_invitations
WHEN EXISTS (SELECT 1 FROM relay_backup_write_lease WHERE singleton = 1 AND expires_at > unixepoch('subsec') * 1000)
BEGIN
  SELECT RAISE(ABORT, 'relay_backup_write_quiesced');
END;

CREATE TRIGGER relay_backup_write_lease_opaque_account_state_insert BEFORE INSERT ON opaque_account_state
WHEN EXISTS (SELECT 1 FROM relay_backup_write_lease WHERE singleton = 1 AND expires_at > unixepoch('subsec') * 1000)
  AND NOT EXISTS (SELECT 1 FROM relay_active_deletion_permit WHERE account_id = NEW.account_id)
BEGIN
  SELECT RAISE(ABORT, 'relay_backup_write_quiesced');
END;

CREATE TRIGGER relay_backup_write_lease_opaque_account_state_update BEFORE UPDATE ON opaque_account_state
WHEN EXISTS (SELECT 1 FROM relay_backup_write_lease WHERE singleton = 1 AND expires_at > unixepoch('subsec') * 1000)
  AND NOT EXISTS (SELECT 1 FROM relay_active_deletion_permit WHERE account_id = NEW.account_id)
BEGIN
  SELECT RAISE(ABORT, 'relay_backup_write_quiesced');
END;

CREATE TRIGGER relay_backup_write_lease_opaque_account_state_delete BEFORE DELETE ON opaque_account_state
WHEN EXISTS (SELECT 1 FROM relay_backup_write_lease WHERE singleton = 1 AND expires_at > unixepoch('subsec') * 1000)
  AND NOT EXISTS (SELECT 1 FROM relay_active_deletion_permit WHERE account_id = OLD.account_id)
BEGIN
  SELECT RAISE(ABORT, 'relay_backup_write_quiesced');
END;

CREATE TRIGGER relay_backup_write_lease_pending_operations_insert BEFORE INSERT ON pending_operations
WHEN EXISTS (SELECT 1 FROM relay_backup_write_lease WHERE singleton = 1 AND expires_at > unixepoch('subsec') * 1000)
  AND NOT EXISTS (SELECT 1 FROM relay_active_deletion_permit WHERE account_id = NEW.account_id)
BEGIN
  SELECT RAISE(ABORT, 'relay_backup_write_quiesced');
END;

CREATE TRIGGER relay_backup_write_lease_pending_operations_update BEFORE UPDATE ON pending_operations
WHEN EXISTS (SELECT 1 FROM relay_backup_write_lease WHERE singleton = 1 AND expires_at > unixepoch('subsec') * 1000)
  AND NOT EXISTS (SELECT 1 FROM relay_active_deletion_permit WHERE account_id = NEW.account_id)
BEGIN
  SELECT RAISE(ABORT, 'relay_backup_write_quiesced');
END;

CREATE TRIGGER relay_backup_write_lease_pending_operations_delete BEFORE DELETE ON pending_operations
WHEN EXISTS (SELECT 1 FROM relay_backup_write_lease WHERE singleton = 1 AND expires_at > unixepoch('subsec') * 1000)
  AND NOT EXISTS (SELECT 1 FROM relay_active_deletion_permit WHERE account_id = OLD.account_id)
BEGIN
  SELECT RAISE(ABORT, 'relay_backup_write_quiesced');
END;

CREATE TRIGGER relay_backup_write_lease_source_move_fences_insert BEFORE INSERT ON source_move_fences
WHEN EXISTS (SELECT 1 FROM relay_backup_write_lease WHERE singleton = 1 AND expires_at > unixepoch('subsec') * 1000)
  AND NOT EXISTS (SELECT 1 FROM relay_active_deletion_permit WHERE account_id = NEW.account_id)
BEGIN
  SELECT RAISE(ABORT, 'relay_backup_write_quiesced');
END;

CREATE TRIGGER relay_backup_write_lease_source_move_fences_update BEFORE UPDATE ON source_move_fences
WHEN EXISTS (SELECT 1 FROM relay_backup_write_lease WHERE singleton = 1 AND expires_at > unixepoch('subsec') * 1000)
  AND NOT EXISTS (SELECT 1 FROM relay_active_deletion_permit WHERE account_id = NEW.account_id)
BEGIN
  SELECT RAISE(ABORT, 'relay_backup_write_quiesced');
END;

CREATE TRIGGER relay_backup_write_lease_source_move_fences_delete BEFORE DELETE ON source_move_fences
WHEN EXISTS (SELECT 1 FROM relay_backup_write_lease WHERE singleton = 1 AND expires_at > unixepoch('subsec') * 1000)
  AND NOT EXISTS (SELECT 1 FROM relay_active_deletion_permit WHERE account_id = OLD.account_id)
BEGIN
  SELECT RAISE(ABORT, 'relay_backup_write_quiesced');
END;

CREATE TRIGGER relay_backup_write_lease_source_move_aborts_insert BEFORE INSERT ON source_move_aborts
WHEN EXISTS (SELECT 1 FROM relay_backup_write_lease WHERE singleton = 1 AND expires_at > unixepoch('subsec') * 1000)
  AND NOT EXISTS (SELECT 1 FROM relay_active_deletion_permit WHERE account_id = NEW.account_id)
BEGIN
  SELECT RAISE(ABORT, 'relay_backup_write_quiesced');
END;

CREATE TRIGGER relay_backup_write_lease_source_move_aborts_update BEFORE UPDATE ON source_move_aborts
WHEN EXISTS (SELECT 1 FROM relay_backup_write_lease WHERE singleton = 1 AND expires_at > unixepoch('subsec') * 1000)
  AND NOT EXISTS (SELECT 1 FROM relay_active_deletion_permit WHERE account_id = NEW.account_id)
BEGIN
  SELECT RAISE(ABORT, 'relay_backup_write_quiesced');
END;

CREATE TRIGGER relay_backup_write_lease_source_move_aborts_delete BEFORE DELETE ON source_move_aborts
WHEN EXISTS (SELECT 1 FROM relay_backup_write_lease WHERE singleton = 1 AND expires_at > unixepoch('subsec') * 1000)
  AND NOT EXISTS (SELECT 1 FROM relay_active_deletion_permit WHERE account_id = OLD.account_id)
BEGIN
  SELECT RAISE(ABORT, 'relay_backup_write_quiesced');
END;

CREATE TRIGGER relay_backup_write_lease_destination_move_installations_insert BEFORE INSERT ON destination_move_installations
WHEN EXISTS (SELECT 1 FROM relay_backup_write_lease WHERE singleton = 1 AND expires_at > unixepoch('subsec') * 1000)
  AND NOT EXISTS (SELECT 1 FROM relay_active_deletion_permit WHERE account_id = NEW.account_id)
BEGIN
  SELECT RAISE(ABORT, 'relay_backup_write_quiesced');
END;

CREATE TRIGGER relay_backup_write_lease_destination_move_installations_update BEFORE UPDATE ON destination_move_installations
WHEN EXISTS (SELECT 1 FROM relay_backup_write_lease WHERE singleton = 1 AND expires_at > unixepoch('subsec') * 1000)
  AND NOT EXISTS (SELECT 1 FROM relay_active_deletion_permit WHERE account_id = NEW.account_id)
BEGIN
  SELECT RAISE(ABORT, 'relay_backup_write_quiesced');
END;

CREATE TRIGGER relay_backup_write_lease_destination_move_installations_delete BEFORE DELETE ON destination_move_installations
WHEN EXISTS (SELECT 1 FROM relay_backup_write_lease WHERE singleton = 1 AND expires_at > unixepoch('subsec') * 1000)
  AND NOT EXISTS (SELECT 1 FROM relay_active_deletion_permit WHERE account_id = OLD.account_id)
BEGIN
  SELECT RAISE(ABORT, 'relay_backup_write_quiesced');
END;

CREATE TRIGGER relay_backup_write_lease_account_write_leases_insert BEFORE INSERT ON account_write_leases
WHEN EXISTS (SELECT 1 FROM relay_backup_write_lease WHERE singleton = 1 AND expires_at > unixepoch('subsec') * 1000)
  AND NOT EXISTS (SELECT 1 FROM relay_active_deletion_permit WHERE account_id = NEW.account_id)
BEGIN
  SELECT RAISE(ABORT, 'relay_backup_write_quiesced');
END;

CREATE TRIGGER relay_backup_write_lease_account_write_leases_update BEFORE UPDATE ON account_write_leases
WHEN EXISTS (SELECT 1 FROM relay_backup_write_lease WHERE singleton = 1 AND expires_at > unixepoch('subsec') * 1000)
  AND NOT EXISTS (SELECT 1 FROM relay_active_deletion_permit WHERE account_id = NEW.account_id)
BEGIN
  SELECT RAISE(ABORT, 'relay_backup_write_quiesced');
END;

CREATE TRIGGER relay_backup_write_lease_account_write_leases_delete BEFORE DELETE ON account_write_leases
WHEN EXISTS (SELECT 1 FROM relay_backup_write_lease WHERE singleton = 1 AND expires_at > unixepoch('subsec') * 1000)
  AND NOT EXISTS (SELECT 1 FROM relay_active_deletion_permit WHERE account_id = OLD.account_id)
BEGIN
  SELECT RAISE(ABORT, 'relay_backup_write_quiesced');
END;

CREATE TRIGGER relay_backup_write_lease_inbox_acknowledgements_insert BEFORE INSERT ON inbox_acknowledgements
WHEN EXISTS (SELECT 1 FROM relay_backup_write_lease WHERE singleton = 1 AND expires_at > unixepoch('subsec') * 1000)
  AND NOT EXISTS (SELECT 1 FROM relay_active_deletion_permit WHERE account_id = NEW.account_id)
BEGIN
  SELECT RAISE(ABORT, 'relay_backup_write_quiesced');
END;

CREATE TRIGGER relay_backup_write_lease_inbox_acknowledgements_update BEFORE UPDATE ON inbox_acknowledgements
WHEN EXISTS (SELECT 1 FROM relay_backup_write_lease WHERE singleton = 1 AND expires_at > unixepoch('subsec') * 1000)
  AND NOT EXISTS (SELECT 1 FROM relay_active_deletion_permit WHERE account_id = NEW.account_id)
BEGIN
  SELECT RAISE(ABORT, 'relay_backup_write_quiesced');
END;

CREATE TRIGGER relay_backup_write_lease_inbox_acknowledgements_delete BEFORE DELETE ON inbox_acknowledgements
WHEN EXISTS (SELECT 1 FROM relay_backup_write_lease WHERE singleton = 1 AND expires_at > unixepoch('subsec') * 1000)
  AND NOT EXISTS (SELECT 1 FROM relay_active_deletion_permit WHERE account_id = OLD.account_id)
BEGIN
  SELECT RAISE(ABORT, 'relay_backup_write_quiesced');
END;

CREATE TRIGGER relay_backup_write_lease_relay_inbox_mutation_checkpoint_insert BEFORE INSERT ON relay_inbox_mutation_checkpoint
WHEN EXISTS (SELECT 1 FROM relay_backup_write_lease WHERE singleton = 1 AND expires_at > unixepoch('subsec') * 1000)
  AND NOT EXISTS (SELECT 1 FROM relay_active_deletion_permit WHERE account_id = NEW.account_id)
BEGIN
  SELECT RAISE(ABORT, 'relay_backup_write_quiesced');
END;

CREATE TRIGGER relay_backup_write_lease_relay_inbox_mutation_checkpoint_update BEFORE UPDATE ON relay_inbox_mutation_checkpoint
WHEN EXISTS (SELECT 1 FROM relay_backup_write_lease WHERE singleton = 1 AND expires_at > unixepoch('subsec') * 1000)
  AND NOT EXISTS (SELECT 1 FROM relay_active_deletion_permit WHERE account_id = NEW.account_id)
BEGIN
  SELECT RAISE(ABORT, 'relay_backup_write_quiesced');
END;

CREATE TRIGGER relay_backup_write_lease_relay_inbox_mutation_checkpoint_delete BEFORE DELETE ON relay_inbox_mutation_checkpoint
WHEN EXISTS (SELECT 1 FROM relay_backup_write_lease WHERE singleton = 1 AND expires_at > unixepoch('subsec') * 1000)
  AND NOT EXISTS (SELECT 1 FROM relay_active_deletion_permit WHERE account_id = OLD.account_id)
BEGIN
  SELECT RAISE(ABORT, 'relay_backup_write_quiesced');
END;

CREATE TRIGGER relay_backup_write_lease_backup_move_partitions_insert BEFORE INSERT ON backup_move_partitions
WHEN EXISTS (SELECT 1 FROM relay_backup_write_lease WHERE singleton = 1 AND expires_at > unixepoch('subsec') * 1000)
  AND NOT EXISTS (SELECT 1 FROM relay_active_deletion_permit WHERE account_id = NEW.account_id)
BEGIN
  SELECT RAISE(ABORT, 'relay_backup_write_quiesced');
END;

CREATE TRIGGER relay_backup_write_lease_backup_move_partitions_update BEFORE UPDATE ON backup_move_partitions
WHEN EXISTS (SELECT 1 FROM relay_backup_write_lease WHERE singleton = 1 AND expires_at > unixepoch('subsec') * 1000)
  AND NOT EXISTS (SELECT 1 FROM relay_active_deletion_permit WHERE account_id = NEW.account_id)
BEGIN
  SELECT RAISE(ABORT, 'relay_backup_write_quiesced');
END;

CREATE TRIGGER relay_backup_write_lease_backup_move_partitions_delete BEFORE DELETE ON backup_move_partitions
WHEN EXISTS (SELECT 1 FROM relay_backup_write_lease WHERE singleton = 1 AND expires_at > unixepoch('subsec') * 1000)
  AND NOT EXISTS (SELECT 1 FROM relay_active_deletion_permit WHERE account_id = OLD.account_id)
BEGIN
  SELECT RAISE(ABORT, 'relay_backup_write_quiesced');
END;
