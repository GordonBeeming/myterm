CREATE TABLE relay_active_deletion_permit (
  account_id TEXT PRIMARY KEY,
  deleted_at INTEGER NOT NULL
) STRICT;

DROP TRIGGER inbox_acknowledgement_is_retained;

CREATE TRIGGER inbox_acknowledgement_is_retained BEFORE DELETE ON inbox_acknowledgements
WHEN NOT EXISTS (SELECT 1 FROM relay_active_deletion_permit WHERE account_id = OLD.account_id)
BEGIN
  SELECT RAISE(ABORT, 'inbox_acknowledgement_immutable');
END;
