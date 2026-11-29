-- One-shot: point Bambu Lab PLA Basic / PLA Matte spools at the
-- "Plastic Spool w/Cardboard w/Clip" empty-spool profile (already created in Settings).
-- Skips other materials (plain PLA, Silk, PETG, etc.). No-op if the profile is missing.

UPDATE spools
SET
  empty_spool_weight_id = (
    SELECT id FROM empty_spool_weights
    WHERE model = 'Plastic Spool w/Cardboard w/Clip'
    ORDER BY id
    LIMIT 1
  ),
  empty_spool_weight_g = (
    SELECT weight_g FROM empty_spool_weights
    WHERE model = 'Plastic Spool w/Cardboard w/Clip'
    ORDER BY id
    LIMIT 1
  ),
  updated_at = datetime('now')
WHERE brand = 'Bambu Lab'
  AND UPPER(REPLACE(material, '-', ' ')) IN ('PLA BASIC', 'PLA MATTE')
  AND EXISTS (
    SELECT 1 FROM empty_spool_weights
    WHERE model = 'Plastic Spool w/Cardboard w/Clip'
  );

INSERT INTO schema_version (version) VALUES (13);
