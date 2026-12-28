"""Classify under the provider gate while the caller owns the SQLite writer lock."""
import hashlib


def literal(value):
    if value is None:
        return "NULL::text"
    return "convert_from(decode('" + value.encode().hex() + "','hex'),'UTF8')"


def confirmed(db, attempt, grant, image):
    digest = hashlib.sha256(image.encode()).hexdigest()
    db.execute("INSERT INTO retirement VALUES(?,?,?)", (attempt, grant, digest))


def inspect(db, state, sql, identity):
    checkpoint = db.execute("SELECT image FROM witness WHERE id=1").fetchone()
    if checkpoint is None:
        raise ValueError("hold: independent witness unavailable")
    witness, = checkpoint
    pending = db.execute("SELECT attempt,boot,grant,prior,proposed FROM pending").fetchone()
    params = [*(pending or (None,) * 5), witness]
    classifier = "effect_owner.classify_attempt(" + ",".join(map(literal, params)) + "," + identity + ",token)"
    seal = "seal IS NULL"
    if state["phase"] == "closing":
        seal = "(seal IS NULL OR seal=" + literal(state["seal"]) + ")"
    gate = " FROM effect_owner.authority WHERE id=1 AND boot=" + identity + " AND boot=:'src' AND token=:'pin' AND " + seal
    prefix = "BEGIN; SET LOCAL bytea_output=hex; DO $$ BEGIN IF current_setting('synchronous_commit') <> 'remote_apply' THEN PERFORM set_config('synchronous_commit','on',true); END IF; END $$;\n"
    prefix += "SELECT id AS locked" + gate + " FOR UPDATE \\gset\n"
    verdict = sql(prefix + "SELECT " + classifier + gate + "; COMMIT;",
                  src=state["boot"], pin=state["pin"])
    if verdict == "idle":
        return verdict
    if verdict not in ("committed","aborted"):
        raise ValueError("hold: unresolved provider operation or inventory")
    attempt, _, grant, prior, proposed = pending
    if verdict == "aborted":
        db.execute("UPDATE witness SET generation=generation-1,image=? WHERE id=1", (prior,))
    else:
        confirmed(db, attempt, grant, proposed)
    db.execute("INSERT INTO resolutions VALUES(?,?)", (attempt, verdict))
    db.execute("DELETE FROM pending WHERE attempt=?", (attempt,))
    return verdict
