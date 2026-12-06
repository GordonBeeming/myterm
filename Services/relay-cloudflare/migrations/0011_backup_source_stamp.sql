-- Keep pre-account move partitions enumerable without relying on provider recovery APIs.
CREATE TABLE backup_move_partitions (
  account_id TEXT PRIMARY KEY
) STRICT;

CREATE TABLE relay_backup_source_stamp (
  singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
  stamp TEXT NOT NULL CHECK (length(stamp) = 64 AND stamp NOT GLOB '*[^0-9a-f]*')
) STRICT;

CREATE TRIGGER relay_backup_stamp_accounts_insert AFTER INSERT ON accounts
BEGIN
  INSERT INTO relay_backup_source_stamp VALUES (1, lower(hex(randomblob(32))))
  ON CONFLICT (singleton) DO UPDATE SET stamp = excluded.stamp;
END;

CREATE TRIGGER relay_backup_stamp_accounts_update AFTER UPDATE ON accounts
BEGIN
  INSERT INTO relay_backup_source_stamp VALUES (1, lower(hex(randomblob(32))))
  ON CONFLICT (singleton) DO UPDATE SET stamp = excluded.stamp;
END;

CREATE TRIGGER relay_backup_stamp_accounts_delete AFTER DELETE ON accounts
BEGIN
  INSERT INTO relay_backup_source_stamp VALUES (1, lower(hex(randomblob(32))))
  ON CONFLICT (singleton) DO UPDATE SET stamp = excluded.stamp;
END;

CREATE TRIGGER relay_backup_stamp_passkeys_insert AFTER INSERT ON passkeys
BEGIN
  INSERT INTO relay_backup_source_stamp VALUES (1, lower(hex(randomblob(32))))
  ON CONFLICT (singleton) DO UPDATE SET stamp = excluded.stamp;
END;

CREATE TRIGGER relay_backup_stamp_passkeys_update AFTER UPDATE ON passkeys
BEGIN
  INSERT INTO relay_backup_source_stamp VALUES (1, lower(hex(randomblob(32))))
  ON CONFLICT (singleton) DO UPDATE SET stamp = excluded.stamp;
END;

CREATE TRIGGER relay_backup_stamp_passkeys_delete AFTER DELETE ON passkeys
BEGIN
  INSERT INTO relay_backup_source_stamp VALUES (1, lower(hex(randomblob(32))))
  ON CONFLICT (singleton) DO UPDATE SET stamp = excluded.stamp;
END;

CREATE TRIGGER relay_backup_stamp_login_sessions_insert AFTER INSERT ON login_sessions
BEGIN
  INSERT INTO relay_backup_source_stamp VALUES (1, lower(hex(randomblob(32))))
  ON CONFLICT (singleton) DO UPDATE SET stamp = excluded.stamp;
END;

CREATE TRIGGER relay_backup_stamp_login_sessions_update AFTER UPDATE ON login_sessions
BEGIN
  INSERT INTO relay_backup_source_stamp VALUES (1, lower(hex(randomblob(32))))
  ON CONFLICT (singleton) DO UPDATE SET stamp = excluded.stamp;
END;

CREATE TRIGGER relay_backup_stamp_login_sessions_delete AFTER DELETE ON login_sessions
BEGIN
  INSERT INTO relay_backup_source_stamp VALUES (1, lower(hex(randomblob(32))))
  ON CONFLICT (singleton) DO UPDATE SET stamp = excluded.stamp;
END;

CREATE TRIGGER relay_backup_stamp_registration_invitations_insert AFTER INSERT ON registration_invitations
BEGIN
  INSERT INTO relay_backup_source_stamp VALUES (1, lower(hex(randomblob(32))))
  ON CONFLICT (singleton) DO UPDATE SET stamp = excluded.stamp;
END;

CREATE TRIGGER relay_backup_stamp_registration_invitations_update AFTER UPDATE ON registration_invitations
BEGIN
  INSERT INTO relay_backup_source_stamp VALUES (1, lower(hex(randomblob(32))))
  ON CONFLICT (singleton) DO UPDATE SET stamp = excluded.stamp;
END;

CREATE TRIGGER relay_backup_stamp_registration_invitations_delete AFTER DELETE ON registration_invitations
BEGIN
  INSERT INTO relay_backup_source_stamp VALUES (1, lower(hex(randomblob(32))))
  ON CONFLICT (singleton) DO UPDATE SET stamp = excluded.stamp;
END;

CREATE TRIGGER relay_backup_stamp_opaque_account_state_insert AFTER INSERT ON opaque_account_state
BEGIN
  INSERT INTO relay_backup_source_stamp VALUES (1, lower(hex(randomblob(32))))
  ON CONFLICT (singleton) DO UPDATE SET stamp = excluded.stamp;
END;

CREATE TRIGGER relay_backup_stamp_opaque_account_state_update AFTER UPDATE ON opaque_account_state
BEGIN
  INSERT INTO relay_backup_source_stamp VALUES (1, lower(hex(randomblob(32))))
  ON CONFLICT (singleton) DO UPDATE SET stamp = excluded.stamp;
END;

CREATE TRIGGER relay_backup_stamp_opaque_account_state_delete AFTER DELETE ON opaque_account_state
BEGIN
  INSERT INTO relay_backup_source_stamp VALUES (1, lower(hex(randomblob(32))))
  ON CONFLICT (singleton) DO UPDATE SET stamp = excluded.stamp;
END;

CREATE TRIGGER relay_backup_stamp_pending_operations_insert AFTER INSERT ON pending_operations
BEGIN
  INSERT INTO relay_backup_source_stamp VALUES (1, lower(hex(randomblob(32))))
  ON CONFLICT (singleton) DO UPDATE SET stamp = excluded.stamp;
END;

CREATE TRIGGER relay_backup_stamp_pending_operations_update AFTER UPDATE ON pending_operations
BEGIN
  INSERT INTO relay_backup_source_stamp VALUES (1, lower(hex(randomblob(32))))
  ON CONFLICT (singleton) DO UPDATE SET stamp = excluded.stamp;
END;

CREATE TRIGGER relay_backup_stamp_pending_operations_delete AFTER DELETE ON pending_operations
BEGIN
  INSERT INTO relay_backup_source_stamp VALUES (1, lower(hex(randomblob(32))))
  ON CONFLICT (singleton) DO UPDATE SET stamp = excluded.stamp;
END;

CREATE TRIGGER relay_backup_stamp_source_move_fences_insert AFTER INSERT ON source_move_fences
BEGIN
  INSERT INTO relay_backup_source_stamp VALUES (1, lower(hex(randomblob(32))))
  ON CONFLICT (singleton) DO UPDATE SET stamp = excluded.stamp;
END;

CREATE TRIGGER relay_backup_stamp_source_move_fences_update AFTER UPDATE ON source_move_fences
BEGIN
  INSERT INTO relay_backup_source_stamp VALUES (1, lower(hex(randomblob(32))))
  ON CONFLICT (singleton) DO UPDATE SET stamp = excluded.stamp;
END;

CREATE TRIGGER relay_backup_stamp_source_move_fences_delete AFTER DELETE ON source_move_fences
BEGIN
  INSERT INTO relay_backup_source_stamp VALUES (1, lower(hex(randomblob(32))))
  ON CONFLICT (singleton) DO UPDATE SET stamp = excluded.stamp;
END;

CREATE TRIGGER relay_backup_stamp_source_move_aborts_insert AFTER INSERT ON source_move_aborts
BEGIN
  INSERT INTO relay_backup_source_stamp VALUES (1, lower(hex(randomblob(32))))
  ON CONFLICT (singleton) DO UPDATE SET stamp = excluded.stamp;
END;

CREATE TRIGGER relay_backup_stamp_source_move_aborts_update AFTER UPDATE ON source_move_aborts
BEGIN
  INSERT INTO relay_backup_source_stamp VALUES (1, lower(hex(randomblob(32))))
  ON CONFLICT (singleton) DO UPDATE SET stamp = excluded.stamp;
END;

CREATE TRIGGER relay_backup_stamp_source_move_aborts_delete AFTER DELETE ON source_move_aborts
BEGIN
  INSERT INTO relay_backup_source_stamp VALUES (1, lower(hex(randomblob(32))))
  ON CONFLICT (singleton) DO UPDATE SET stamp = excluded.stamp;
END;

CREATE TRIGGER relay_backup_stamp_destination_move_installations_insert AFTER INSERT ON destination_move_installations
BEGIN
  INSERT INTO relay_backup_source_stamp VALUES (1, lower(hex(randomblob(32))))
  ON CONFLICT (singleton) DO UPDATE SET stamp = excluded.stamp;
END;

CREATE TRIGGER relay_backup_stamp_destination_move_installations_update AFTER UPDATE ON destination_move_installations
BEGIN
  INSERT INTO relay_backup_source_stamp VALUES (1, lower(hex(randomblob(32))))
  ON CONFLICT (singleton) DO UPDATE SET stamp = excluded.stamp;
END;

CREATE TRIGGER relay_backup_stamp_destination_move_installations_delete AFTER DELETE ON destination_move_installations
BEGIN
  INSERT INTO relay_backup_source_stamp VALUES (1, lower(hex(randomblob(32))))
  ON CONFLICT (singleton) DO UPDATE SET stamp = excluded.stamp;
END;

CREATE TRIGGER relay_backup_stamp_account_write_leases_insert AFTER INSERT ON account_write_leases
BEGIN
  INSERT INTO relay_backup_source_stamp VALUES (1, lower(hex(randomblob(32))))
  ON CONFLICT (singleton) DO UPDATE SET stamp = excluded.stamp;
END;

CREATE TRIGGER relay_backup_stamp_account_write_leases_update AFTER UPDATE ON account_write_leases
BEGIN
  INSERT INTO relay_backup_source_stamp VALUES (1, lower(hex(randomblob(32))))
  ON CONFLICT (singleton) DO UPDATE SET stamp = excluded.stamp;
END;

CREATE TRIGGER relay_backup_stamp_account_write_leases_delete AFTER DELETE ON account_write_leases
BEGIN
  INSERT INTO relay_backup_source_stamp VALUES (1, lower(hex(randomblob(32))))
  ON CONFLICT (singleton) DO UPDATE SET stamp = excluded.stamp;
END;

CREATE TRIGGER relay_backup_stamp_inbox_acknowledgements_insert AFTER INSERT ON inbox_acknowledgements
BEGIN
  INSERT INTO relay_backup_source_stamp VALUES (1, lower(hex(randomblob(32))))
  ON CONFLICT (singleton) DO UPDATE SET stamp = excluded.stamp;
END;

CREATE TRIGGER relay_backup_stamp_inbox_acknowledgements_update AFTER UPDATE ON inbox_acknowledgements
BEGIN
  INSERT INTO relay_backup_source_stamp VALUES (1, lower(hex(randomblob(32))))
  ON CONFLICT (singleton) DO UPDATE SET stamp = excluded.stamp;
END;

CREATE TRIGGER relay_backup_stamp_inbox_acknowledgements_delete AFTER DELETE ON inbox_acknowledgements
BEGIN
  INSERT INTO relay_backup_source_stamp VALUES (1, lower(hex(randomblob(32))))
  ON CONFLICT (singleton) DO UPDATE SET stamp = excluded.stamp;
END;

CREATE TRIGGER relay_backup_stamp_relay_inbox_mutation_checkpoint_insert AFTER INSERT ON relay_inbox_mutation_checkpoint
BEGIN
  INSERT INTO relay_backup_source_stamp VALUES (1, lower(hex(randomblob(32))))
  ON CONFLICT (singleton) DO UPDATE SET stamp = excluded.stamp;
END;

CREATE TRIGGER relay_backup_stamp_relay_inbox_mutation_checkpoint_update AFTER UPDATE ON relay_inbox_mutation_checkpoint
BEGIN
  INSERT INTO relay_backup_source_stamp VALUES (1, lower(hex(randomblob(32))))
  ON CONFLICT (singleton) DO UPDATE SET stamp = excluded.stamp;
END;

CREATE TRIGGER relay_backup_stamp_relay_inbox_mutation_checkpoint_delete AFTER DELETE ON relay_inbox_mutation_checkpoint
BEGIN
  INSERT INTO relay_backup_source_stamp VALUES (1, lower(hex(randomblob(32))))
  ON CONFLICT (singleton) DO UPDATE SET stamp = excluded.stamp;
END;

CREATE TRIGGER relay_backup_stamp_backup_move_partitions_insert AFTER INSERT ON backup_move_partitions
BEGIN
  INSERT INTO relay_backup_source_stamp VALUES (1, lower(hex(randomblob(32))))
  ON CONFLICT (singleton) DO UPDATE SET stamp = excluded.stamp;
END;

CREATE TRIGGER relay_backup_stamp_backup_move_partitions_update AFTER UPDATE ON backup_move_partitions
BEGIN
  INSERT INTO relay_backup_source_stamp VALUES (1, lower(hex(randomblob(32))))
  ON CONFLICT (singleton) DO UPDATE SET stamp = excluded.stamp;
END;

CREATE TRIGGER relay_backup_stamp_backup_move_partitions_delete AFTER DELETE ON backup_move_partitions
BEGIN
  INSERT INTO relay_backup_source_stamp VALUES (1, lower(hex(randomblob(32))))
  ON CONFLICT (singleton) DO UPDATE SET stamp = excluded.stamp;
END;
