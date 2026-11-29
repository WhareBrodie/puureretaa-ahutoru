-- One-shot follow-up: inventory stores Bambu Lab PLA Basic as material "PLA"
-- (not "PLA Basic"). Point those spools at Plastic Spool w/Cardboard w/Clip.
-- Does not touch PLA-MATTE / PLA-SILK / PLA-GLOW / PLA-DUAL / PLA-MARBLE / etc.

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
  AND UPPER(REPLACE(material, '-', ' ')) = 'PLA'
  AND EXISTS (
    SELECT 1 FROM empty_spool_weights
    WHERE model = 'Plastic Spool w/Cardboard w/Clip'
  );

INSERT INTO schema_version (version) VALUES (14);
