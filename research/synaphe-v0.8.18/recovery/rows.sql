-- Installed on the fenced, single-tenant provider. A row is (relation, key,
-- canonical text). Only changed rows go to the WAL-backed receipt.
CREATE TABLE IF NOT EXISTS effect_owner.tip(
  id integer PRIMARY KEY CHECK(id=1), revision text NOT NULL,
  generation bigint NOT NULL CHECK(generation>=0), lineage text NOT NULL,
  fingerprint text NOT NULL);
CREATE TABLE IF NOT EXISTS effect_owner.operation_receipt(
  attempt text PRIMARY KEY, token text NOT NULL, image text NOT NULL);

CREATE OR REPLACE VIEW effect_owner.inventory18 AS
  SELECT 'account' AS rel, id::text AS k, to_jsonb(a)::text AS body FROM effect_owner.account a
  UNION ALL SELECT 'exposure', op::text, to_jsonb(e)::text FROM effect_owner.exposure e
  UNION ALL SELECT 'decision', business, to_jsonb(d)::text FROM effect_owner.decision d;

CREATE OR REPLACE FUNCTION effect_owner.snapshot18() RETURNS jsonb LANGUAGE sql STABLE AS $$
  SELECT jsonb_agg(jsonb_build_array(rel,k,body) ORDER BY rel COLLATE "C", k COLLATE "C")
    FROM effect_owner.inventory18
$$;

CREATE OR REPLACE FUNCTION effect_owner.fingerprint(data text) RETURNS text
LANGUAGE sql IMMUTABLE STRICT AS $$
  SELECT encode(sha256(convert_to(data,'UTF8')),'hex')
$$;

-- Compare the independent, already checked predecessor with the final rows
-- inside the effect transaction. Two writes to the same key give one net edit.
CREATE OR REPLACE FUNCTION effect_owner.delta18(prior jsonb, successor jsonb) RETURNS jsonb
LANGUAGE sql IMMUTABLE AS $$
  WITH a AS (SELECT x->>0 rel, x->>1 k, x->>2 old FROM jsonb_array_elements(prior) x),
       b AS (SELECT x->>0 rel, x->>1 k, x->>2 new FROM jsonb_array_elements(successor) x)
  SELECT jsonb_agg(jsonb_build_array(rel,k,old,new) ORDER BY rel COLLATE "C", k COLLATE "C")
  FROM a FULL JOIN b USING(rel,k) WHERE old IS DISTINCT FROM new
$$;

-- base = [predecessor UUID, confirmed generation, database lineage, keyed rows]
-- The pending proof is byte-for-byte identical to the single transaction receipt.
CREATE OR REPLACE FUNCTION effect_owner.propose18(base jsonb, verb text, packet bytea)
RETURNS TABLE(proof text,digest text) LANGUAGE plpgsql AS $$
DECLARE
  actual jsonb := effect_owner.snapshot18();
  edits jsonb := effect_owner.delta18(base->3,actual);
  attempt_id text := gen_random_uuid()::text;
  gate effect_owner.authority%ROWTYPE;
BEGIN
  IF edits IS NULL THEN RETURN; END IF;
  IF verb='' OR octet_length(packet)=0 THEN RAISE EXCEPTION 'missing operation'; END IF;
  SELECT * INTO STRICT gate FROM effect_owner.authority WHERE id=1 AND seal IS NULL;
  UPDATE effect_owner.tip SET revision=attempt_id, generation=generation+1,
      fingerprint=effect_owner.fingerprint(actual::text)
    WHERE id=1 AND revision=base->>0 AND generation=(base->>1)::bigint AND lineage=base->>2
      AND fingerprint=effect_owner.fingerprint((base->3)::text);
  IF NOT FOUND THEN RAISE EXCEPTION 'changed predecessor'; END IF;
  proof := jsonb_build_array(18,attempt_id,base->0,(base->>1)::bigint+1,base->2,
             gate.boot,gate.token,verb,encode(packet,'hex'),edits)::text;
  digest := effect_owner.fingerprint(proof);
  INSERT INTO effect_owner.operation_receipt VALUES(attempt_id,gate.token,proof);
  RETURN NEXT;
END $$;

-- Use the same classifier at inquiry, readiness, retirement and transfer.
-- The caller has drained the previous transaction via the authority lock.
CREATE OR REPLACE FUNCTION effect_owner.classify18(
  base jsonb, proof text, digest text, source_boot text, pin text, live_boot text)
RETURNS text LANGUAGE plpgsql STABLE AS $$
DECLARE
  tip effect_owner.tip%ROWTYPE;
  receipt effect_owner.operation_receipt%ROWTYPE;
  actual jsonb := effect_owner.snapshot18();
  p jsonb := proof::jsonb;
  predecessor boolean;
BEGIN
  SELECT * INTO STRICT tip FROM effect_owner.tip WHERE id=1;
  IF tip.lineage IS DISTINCT FROM base->>2 OR
     tip.lineage IS DISTINCT FROM split_part(live_boot,'/',1)||'/'||split_part(live_boot,'/',2) OR
     tip.fingerprint IS DISTINCT FROM effect_owner.fingerprint(actual::text)
    THEN RETURN 'held'; END IF;
  predecessor := tip.revision=base->>0 AND tip.generation=(base->>1)::bigint AND actual=base->3;
  IF proof IS NULL THEN
    RETURN CASE WHEN predecessor AND digest IS NULL THEN 'idle' ELSE 'held' END;
  END IF;
  IF proof IS DISTINCT FROM p::text OR digest IS DISTINCT FROM effect_owner.fingerprint(proof)
     OR jsonb_array_length(p) IS DISTINCT FROM 10 OR p->0 IS DISTINCT FROM '18'::jsonb
     OR p->2 IS DISTINCT FROM base->0 OR p->3 IS DISTINCT FROM to_jsonb((base->>1)::bigint+1)
     OR p->4 IS DISTINCT FROM base->2 OR p->>5 IS DISTINCT FROM source_boot
     OR p->>6 IS DISTINCT FROM pin OR coalesce(p->>7,'')='' OR coalesce(p->>8,'')=''
     OR coalesce(jsonb_array_length(p->9),0)=0
    THEN RETURN 'invalid proposal'; END IF;
  SELECT * INTO receipt FROM effect_owner.operation_receipt WHERE attempt=p->>1;
  IF NOT FOUND THEN
    IF predecessor AND source_boot=live_boot THEN RETURN 'aborted'; END IF;
    RETURN 'missing receipt';
  END IF;
  IF receipt.token=pin AND receipt.image=proof AND tip.revision=p->>1
     AND tip.generation=(p->>3)::bigint AND effect_owner.delta18(base->3,actual)=p->9
    THEN RETURN 'committed'; END IF;
  RETURN 'conflicting receipt or inventory';
END $$;
