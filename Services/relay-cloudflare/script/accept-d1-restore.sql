-- Run only after reconciling the restored database under the paused R2 marker.
-- Supply that reviewed marker's generation as the first D1 query parameter.
INSERT INTO relay_restore_control (singleton, generation) VALUES (1, ?1)
ON CONFLICT(singleton) DO UPDATE SET generation = excluded.generation;
