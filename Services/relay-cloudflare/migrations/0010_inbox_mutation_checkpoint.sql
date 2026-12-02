CREATE TABLE relay_inbox_mutation_checkpoint (
  account_id TEXT PRIMARY KEY REFERENCES accounts(id) ON DELETE CASCADE,
  stamp TEXT NOT NULL CHECK (length(stamp) = 64 AND stamp NOT GLOB '*[^0-9a-f]*')
) STRICT;
