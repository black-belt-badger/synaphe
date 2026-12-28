-- One administrative receipt per activation. The exact point is retained
-- intentionally. This table is never used to bypass normal authority replay.
CREATE TABLE synaphe08.activation (
  aid bigint NOT NULL REFERENCES synaphe08.authority,
  request_bytes bytea NOT NULL,
  source_uid uuid NOT NULL,
  target_uid uuid NOT NULL,
  required_point bytea NOT NULL,
  PRIMARY KEY (aid,request_bytes),
  UNIQUE (aid,source_uid),
  UNIQUE (aid,target_uid),
  CHECK (target_uid <> source_uid)
);
CREATE TABLE synaphe08.handover_install (
  singleton boolean PRIMARY KEY CHECK(singleton),
  ddl bytea NOT NULL
);
REVOKE ALL ON synaphe08.activation, synaphe08.handover_install FROM PUBLIC;
CREATE TRIGGER immutable BEFORE UPDATE OR DELETE OR TRUNCATE ON synaphe08.activation
  FOR EACH STATEMENT EXECUTE FUNCTION synaphe08.reject_change();
CREATE TRIGGER immutable BEFORE UPDATE OR DELETE OR TRUNCATE ON synaphe08.handover_install
  FOR EACH STATEMENT EXECUTE FUNCTION synaphe08.reject_change();
