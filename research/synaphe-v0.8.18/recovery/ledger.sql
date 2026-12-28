-- The independent store never advances its confirmed head speculatively.
CREATE TABLE head(
  id INTEGER PRIMARY KEY CHECK(id=1), revision TEXT NOT NULL,
  generation INTEGER NOT NULL CHECK(generation>=0), lineage TEXT NOT NULL);
CREATE TABLE inventory(
  rel TEXT NOT NULL, k TEXT NOT NULL, body TEXT NOT NULL, PRIMARY KEY(rel,k),
  CHECK(CASE rel
    WHEN 'account' THEN k='1' AND json_extract(body,'$.id') IS 1
    WHEN 'exposure' THEN k IS json_extract(body,'$.op')
    WHEN 'decision' THEN k IS json_extract(body,'$.business')
    ELSE 0 END)) WITHOUT ROWID;
CREATE UNIQUE INDEX exposure_business ON inventory(json_extract(body,'$.business')) WHERE rel='exposure';
CREATE UNIQUE INDEX decision_operation ON inventory(json_extract(body,'$.op')) WHERE rel='decision';
CREATE TABLE pending(
  id INTEGER PRIMARY KEY CHECK(id=1), proof TEXT NOT NULL, digest TEXT NOT NULL,
  attempt TEXT GENERATED ALWAYS AS (json_extract(proof,'$[1]')) STORED UNIQUE NOT NULL);
CREATE TABLE IF NOT EXISTS resolutions(attempt TEXT PRIMARY KEY,outcome TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS retirement(attempt TEXT PRIMARY KEY, grant TEXT NOT NULL,digest TEXT NOT NULL);
-- Keep the branch and exact receipt fingerprint independently, even after
-- the provider receipt and retirement queue entry are gone.
CREATE TABLE history18(
  attempt TEXT PRIMARY KEY, predecessor TEXT NOT NULL, generation INTEGER NOT NULL,
  digest TEXT NOT NULL, outcome TEXT NOT NULL);
CREATE VIEW evidence AS
  SELECT json_array(revision,generation,lineage,
    (SELECT json_group_array(json_array(rel,k,body)) FROM
      (SELECT rel,k,body FROM inventory ORDER BY rel,k))) AS base, proof, digest
  FROM head h LEFT JOIN pending p ON p.id=h.id WHERE h.id=1
    AND NOT EXISTS(SELECT 1 FROM resolutions WHERE attempt=p.attempt);
CREATE VIEW edits AS
  SELECT j.key AS pos, json_extract(j.value,'$[0]') AS rel, json_extract(j.value,'$[1]') AS k,
         json_extract(j.value,'$[2]') AS prior, json_extract(j.value,'$[3]') AS successor
  FROM pending p,json_each(p.proof,'$[9]') j;

-- Both callers resolve by this one insertion in their IMMEDIATE transaction.
CREATE TRIGGER resolve18 AFTER INSERT ON resolutions BEGIN
  SELECT CASE WHEN NEW.outcome NOT IN ('committed','aborted') OR NOT EXISTS(
    SELECT 1 FROM pending p,head h WHERE p.attempt=NEW.attempt
      AND json_extract(proof,'$[0]')=18 AND json_extract(proof,'$[2]')=h.revision
      AND json_extract(proof,'$[3]')=h.generation+1 AND json_extract(proof,'$[4]')=h.lineage)
    OR NOT EXISTS(SELECT 1 FROM edits)
    OR EXISTS(SELECT 1 FROM edits e LEFT JOIN inventory i USING(rel,k)
      WHERE e.prior IS NOT i.body OR e.prior IS e.successor)
    OR EXISTS(SELECT 1 FROM edits a JOIN edits b ON a.pos+1=b.pos WHERE (a.rel,a.k)>=(b.rel,b.k))
    THEN RAISE(ABORT,'invalid proposal or predecessor') END;
  INSERT INTO history18 SELECT attempt,json_extract(proof,'$[2]'),json_extract(proof,'$[3]'),
    digest,NEW.outcome FROM pending;
  DELETE FROM inventory WHERE NEW.outcome='committed' AND (rel,k) IN (SELECT rel,k FROM edits);
  INSERT INTO inventory SELECT rel,k,successor FROM edits
    WHERE NEW.outcome='committed' AND successor IS NOT NULL;
  UPDATE head SET revision=NEW.attempt,generation=generation+1 WHERE NEW.outcome='committed';
  INSERT INTO retirement SELECT attempt,json_extract(proof,'$[6]'),digest FROM pending
    WHERE NEW.outcome='committed';
  DELETE FROM pending WHERE attempt=NEW.attempt;
END;
