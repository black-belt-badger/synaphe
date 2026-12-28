CREATE OR REPLACE FUNCTION effect_owner.classify_attempt(
    attempt_id text, source_boot text, original_grant text, predecessor text,
    proposal text, witness text, live_boot text, live_grant text)
RETURNS text LANGUAGE sql STABLE AS $$
    SELECT CASE
      WHEN attempt_id IS NULL AND witness = w.image THEN 'idle'
      WHEN witness = proposal AND live_grant = original_grant AND w.image = proposal
        AND r.token = original_grant AND r.image = proposal THEN 'committed'
      WHEN witness = proposal AND live_boot = source_boot AND live_grant = original_grant
        AND w.image = predecessor AND r.attempt IS NULL THEN 'aborted'
      WHEN attempt_id IS NOT NULL AND w.image = proposal AND r.attempt IS NULL
        THEN 'missing receipt'
      WHEN r.attempt IS NOT NULL THEN 'conflicting receipt or inventory'
      ELSE 'held' END
    FROM effect_owner.witness_image w
    LEFT JOIN effect_owner.operation_receipt r ON r.attempt = attempt_id
$$;
