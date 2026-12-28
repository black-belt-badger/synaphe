-- One root per authority. Legacy bindings are retained byte-for-byte.
-- Only the trusted administration role may advance the chain head.
CREATE TABLE IF NOT EXISTS synaphe08.lineage (
  aid bigint PRIMARY KEY REFERENCES synaphe08.authority,
  origin uuid NOT NULL,
  legacy_count bigint NOT NULL CHECK(legacy_count>=0),
  depth bigint NOT NULL CHECK(depth>=legacy_count),
  head bytea NOT NULL CHECK(octet_length(head)=32)
);
REVOKE ALL ON synaphe08.lineage FROM PUBLIC;
ALTER TABLE synaphe08.authority DROP CONSTRAINT authority_version_check,
  ADD CONSTRAINT authority_version_check CHECK(version IN (1,2,3));
