ALTER TABLE passkey_challenges ADD COLUMN registration_attempt TEXT
  CHECK (registration_attempt IS NULL OR (purpose = 'register' AND invitation_hash IS NOT NULL AND length(registration_attempt) = 64));
