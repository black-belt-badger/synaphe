"""Controlled PostgreSQL effect-owner handoff. Keep the SQLite ledger outside both backups."""
import maintenance
import argparse
import hashlib
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import uuid

IDENTITY = """(SELECT system_identifier::text||'/'||oid::text||'/'||
 extract(epoch from pg_postmaster_start_time())::text FROM pg_control_system(),pg_database
 WHERE datname=current_database() AND NOT pg_is_in_recovery() AND current_setting('fsync')='on')"""
# A canonical inventory for the small, single-tenant reference owner.
IMAGE = """jsonb_build_array(
 (SELECT jsonb_agg(to_jsonb(a) ORDER BY id) FROM effect_owner.account a),
 (SELECT jsonb_agg(to_jsonb(e) ORDER BY business COLLATE "C") FROM effect_owner.exposure e),
 (SELECT jsonb_agg(to_jsonb(d) ORDER BY business COLLATE "C") FROM effect_owner.decision d))"""
def sql(statement, **variables):
    args = ["psql", "-XAtq", "-v", "ON_ERROR_STOP=1"]
    for key, value in variables.items():
        args.extend(["-v", key+"="+value])
    proc = subprocess.run(args+["-d", os.environ["SYNAPHE_EFFECT_DSN"]],input=statement,
                          text=True,capture_output=True,timeout=60)
    if proc.returncode:
        raise RuntimeError(proc.stderr.strip())
    return proc.stdout.strip()

def boot():
    result = sql("SELECT "+IDENTITY+";")
    if len(result.split("/")) != 3:
        raise ValueError("provider unavailable")
    return result


# The only valid fresh checkpoint is the untouched reference installation.
# Budget.open 200000 encoded by the receiver's budget-service/1 codec.
INITIAL = """(SELECT count(*)=1 AND bool_and(id=1 AND bookings=0 AND clock=6 AND
 encode(budget,'hex')='000000000000000e6275646765742d7365727669636500000000000000000100000000000000120000030d4000000000000000000000000000')
 FROM effect_owner.account) AND NOT EXISTS(SELECT FROM effect_owner.exposure)
 AND NOT EXISTS(SELECT FROM effect_owner.decision)"""
BEGIN = """BEGIN; SET LOCAL bytea_output=hex;
 DO $$ BEGIN IF current_setting('synchronous_commit') <> 'remote_apply' THEN
   PERFORM set_config('synchronous_commit','on',true); END IF; END $$;
"""
LOCK = """LOCK TABLE effect_owner.authority,effect_owner.account,effect_owner.exposure,
 effect_owner.decision IN EXCLUSIVE MODE;
"""
literal = maintenance.literal


def install_ledger(db):
    # executescript would commit the caller's transaction before the DDL.
    statement = ""
    for line in Path(__file__).with_name("ledger.sql").read_text().splitlines(True):
        statement += line
        if sqlite3.complete_statement(statement):
            db.execute(statement)
            statement = ""
    if statement.strip():
        raise ValueError("incomplete schema")


def checkpoint(db, state, old, current, legacy):
    generation = 0
    condition = INITIAL
    if legacy:
        generation, image = db.execute("SELECT generation,image FROM witness WHERE id=1").fetchone()
        condition = IMAGE + "::text=" + literal(image)
    lineage = current.rsplit("/", 1)[0]
    # The checkpoint UUID and replacement grant are already durable. A retry
    # accepts only the same frozen predecessor or this exact installed tip.
    rows = sql(BEGIN + LOCK + Path(__file__).with_name("rows.sql").read_text() + """
        SELECT id FROM effect_owner.authority WHERE boot=""" + IDENTITY + """
          AND boot=:'src' AND token IN (:'old',:'pin') AND seal IS NULL
          AND """ + condition + """ AND (SELECT count(*) FROM effect_owner.account)=1 \\gset
        INSERT INTO effect_owner.tip
          SELECT 1,:'revision',:generation,:'lineage',effect_owner.fingerprint(effect_owner.snapshot18()::text)
          WHERE EXISTS(SELECT FROM effect_owner.authority WHERE token=:'old');
        SELECT id FROM effect_owner.tip WHERE revision=:'revision' AND generation=:generation
          AND lineage=:'lineage' AND fingerprint=effect_owner.fingerprint(effect_owner.snapshot18()::text) \\gset
        UPDATE effect_owner.authority SET token=:'pin' WHERE token=:'old';
        SELECT effect_owner.snapshot18(); COMMIT;""", src=current, old=old, pin=state["enrollment"],
        revision=state["checkpoint"], generation=str(generation), lineage=lineage)
    if legacy:
        db.execute("DROP TABLE pending")
        db.execute("DROP TABLE witness")
    install_ledger(db)
    db.execute("INSERT INTO head VALUES(1,?,?,?)", (state["checkpoint"], generation, lineage))
    db.executemany("INSERT INTO inventory VALUES(?,?,?)", json.loads(rows))
    return generation


def evidence(db, state, current):
    row = db.execute("SELECT base,proof,digest FROM evidence").fetchone()
    if not row:
        raise ValueError("hold: missing witness or duplicate attempt")
    args = [*row, state["boot"], state["pin"], current]
    return "effect_owner.classify18(" + literal(row[0]) + "::jsonb," + ",".join(map(literal, args[1:])) + ")"


def locked(db, state, current, gate, actions="", *, resolve=False):
    # Drain first, then classify in a fresh READ COMMITTED statement. psql
    # requires exactly one row for each gset or rolls back on disconnect.
    allowed = "('idle','committed','aborted')" if resolve else "('idle','committed')"
    query = BEGIN + LOCK + """
        SELECT id FROM effect_owner.authority WHERE """ + IDENTITY + "=" + literal(current) + """
          AND (""" + gate + """) FOR UPDATE \\gset
        SELECT """ + evidence(db, state, current) + """ AS verdict \\gset
        SELECT 1 AS verified WHERE :'verdict' IN """ + allowed + """ \\gset
        SELECT :'verdict';
    """ + actions + "\nCOMMIT;"
    result = sql(query).splitlines()
    if resolve and result[0] != "idle":
        db.execute("INSERT INTO resolutions SELECT attempt,? FROM pending", (result[0],))
    return result[1:]


def compact(db, state, current, gate, limit):
    if not 1 <= limit <= 128:
        raise ValueError("batch size must be 1..128")
    batch = db.execute("""SELECT r.attempt,r.grant,r.digest FROM retirement r
        JOIN resolutions s USING(attempt) WHERE s.outcome='committed'
        AND NOT EXISTS(SELECT 1 FROM pending p WHERE p.attempt=r.attempt)
        ORDER BY r.rowid LIMIT ?""", (limit,)).fetchall()
    actions = ""
    if batch:
        values = ",".join("(" + ",".join(map(literal, row)) + ")" for row in batch)
        actions = """WITH batch(attempt,pin,digest) AS (VALUES """ + values + """),
          eligible AS (SELECT b.attempt FROM batch b LEFT JOIN effect_owner.operation_receipt r USING(attempt)
            WHERE r.attempt IS NULL OR (r.token=b.pin AND effect_owner.fingerprint(r.image)=b.digest)),
          removed AS (DELETE FROM effect_owner.operation_receipt WHERE attempt IN (SELECT attempt FROM eligible)
            AND (SELECT count(*) FROM eligible)=(SELECT count(*) FROM batch)
            RETURNING octet_length(image) AS bytes)
          SELECT json_build_array((SELECT count(*) FROM eligible),count(*),coalesce(sum(bytes),0)) FROM removed;"""
    rows = locked(db, state, current, gate, actions)
    eligible, removed, size = json.loads(rows[0]) if batch else (0, 0, 0)
    if eligible != len(batch):
        raise ValueError("hold: conflicting receipt in batch")
    db.executemany("DELETE FROM retirement WHERE attempt=?", [(r[0],) for r in batch])
    pending, = db.execute("SELECT count(*) FROM pending").fetchone()
    db.commit()
    return json.dumps(dict(batch_eligible=eligible, removed=removed, image_bytes=size, pending=pending))


def authority(boot_id, grant, seal=None):
    return ("boot=" + literal(boot_id) + " AND token=" + literal(grant) +
            " AND seal IS NOT DISTINCT FROM " + literal(seal))


def transition(db, action, old, target, binary, previous_binary=None, batch=32):
    digest = hashlib.sha256(Path(binary).read_bytes()).hexdigest()
    dsn = os.environ["SYNAPHE_EFFECT_DSN"]
    db.execute("BEGIN IMMEDIATE")
    saved = db.execute("SELECT state FROM authority WHERE id=1").fetchone()
    state = json.loads(saved[0]) if saved else {}

    def persist(**changes):
        state.update(changes)
        db.execute("INSERT OR REPLACE INTO authority VALUES(1,?)", (json.dumps(state),))
        db.execute("""CREATE TABLE IF NOT EXISTS transitions(
            revision INTEGER PRIMARY KEY, phase TEXT NOT NULL, source_boot TEXT,
            marker TEXT, target_boot TEXT, witness_generation INTEGER)""")
        db.execute("""INSERT INTO transitions(phase,source_boot,marker,target_boot,witness_generation)
                    VALUES(?,?,?,?,?)""", (state["phase"],state.get("boot"),state.get("seal"),
                    state.get("candidate"),state.get("witness_generation")))
        db.commit()

    def resume(**changes):
        persist(**changes)
        return transition(db, action, old, target, binary, previous_binary, batch)

    current = boot()
    if action == "init":
        if state or old != current or sql("SELECT id FROM effect_owner.authority WHERE " +
                authority(current, old) + " AND " + INITIAL + ";") != "1":
            raise ValueError("expected pristine provider")
        persist(phase="registered", pin=old, boot=current, endpoint=dsn, build=digest)
        return old
    if not state:
        raise ValueError("missing independent authority")
    source = state["boot"]
    local = dsn == state["endpoint"]
    phase = state["phase"]
    live = authority(source, state["pin"])
    if action in ("enroll", "upgrade-v17"):
        legacy = action == "upgrade-v17"
        if current != source or not local:
            raise ValueError("enrollment requires the registered live source")
        if (phase == "active" and state.get("enrolled_from") == old and state["build"] == digest
                and state.get("attempt_protocol") == 18 and state["pin"] == state["enrollment"]):
            locked(db, state, current, live)
            return state["pin"]
        if old != state["pin"]:
            raise ValueError("wrong checkpoint predecessor")
        if phase != "enrolling":
            if legacy:
                if (phase != "active" or state.get("maintenance_version") != 17
                        or state.get("attempt_protocol") != 16 or not previous_binary
                        or hashlib.sha256(Path(previous_binary).read_bytes()).hexdigest() != state["build"]):
                    raise ValueError("expected original active v17 deployment")
                # Original full images and classifier are authoritative until
                # resolution commits. Never turn a missing proposal into a base.
                maintenance.inspect(db, state, sql, IDENTITY)
                generation, = db.execute("SELECT generation FROM witness WHERE id=1").fetchone()
                committed, = db.execute("SELECT count(*) FROM resolutions WHERE outcome='committed'").fetchone()
                if generation != committed or db.execute("SELECT 1 FROM pending").fetchone():
                    raise ValueError("unresolved legacy proposal")
            elif phase != "registered" or digest != state["build"]:
                raise ValueError("expected registered fresh deployment")
            return resume(phase="enrolling", action=action, checkpoint=str(uuid.uuid4()),
                          enrollment="w18/"+str(uuid.uuid4()), build=digest)
        if state["action"] != action or digest != state["build"]:
            raise ValueError("checkpoint deployment changed")
        generation = checkpoint(db, state, old, current, legacy)
        state.pop("image", None)
        persist(phase="active", pin=state["enrollment"], enrolled_from=old,
                maintenance_version=18, attempt_protocol=18, witness_generation=generation)
        return state["pin"]

    if state.get("attempt_protocol") != 18 or state["build"] != digest:
        raise ValueError("deployment mismatch")
    if (action == "activate" and phase == "active" and old == state.get("previous")
            and local and target == current == source):
        locked(db, state, current, live)
        return state["pin"]
    if state["pin"] != old or current.rsplit("/",1)[0] != source.rsplit("/",1)[0]:
        raise ValueError("wrong grant or lineage")
    if action == "compact":
        if phase != "active" or current != source or not local:
            raise ValueError("expected active source")
        return compact(db, state, current, live, batch)
    if action in ("seal", "recover-seal"):
        recovery = action == "recover-seal"
        if not local or recovery != (current != source) or (recovery and current != target):
            raise ValueError("wrong source incarnation")
        if phase == "active":
            # A planned seal must prove the live grant and complete inventory
            # before closing it. Recheck under lock after persisting Closing.
            if not recovery:
                locked(db, state, current, live, resolve=True)
            return resume(phase="closing", seal=str(uuid.uuid4()), candidate=None)
        if phase not in ("closing", "sealed"):
            raise ValueError("transfer already assigned")
        sealed = authority(source, old, state["seal"])
        gate = sealed if phase == "sealed" else live + " OR " + sealed
        locked(db, state, current, gate, "UPDATE effect_owner.authority SET seal=" +
               literal(state["seal"]) + " WHERE id=1;", resolve=True)
        generation, = db.execute("SELECT generation FROM head").fetchone()
        persist(phase="sealed", witness_generation=generation)
        return "SEALED"

    if target != current or current == source or phase not in ("sealed","assigned"):
        raise ValueError("expected sealed source and distinct target boot")
    sealed = authority(source, old, state["seal"])
    if action == "recover-assignment":
        if state.get("destination") != dsn or current == state["candidate"]:
            raise ValueError("expected restarted assigned candidate")
        if phase == "sealed":
            if state.get("recovered_assignment") != current:
                raise ValueError("assignment not recoverable")
            locked(db, state, current, sealed)
            return "SEALED"
        assigned = authority(state["candidate"], state["grant"])
        locked(db, state, current, sealed + " OR " + assigned,
               "UPDATE effect_owner.authority SET boot=" + literal(source) + ",token=" +
               literal(old) + ",seal=" + literal(state["seal"]) + " WHERE id=1;")
        persist(phase="sealed", recovered_assignment=current)
        return "SEALED"
    if action != "activate":
        raise ValueError("unexpected transition")
    if phase == "sealed":
        locked(db, state, current, sealed)
        return resume(phase="assigned", candidate=current, destination=dsn, grant="w18/"+str(uuid.uuid4()))
    if current != state["candidate"] or state["destination"] != dsn:
        raise ValueError("candidate not assigned")
    grant = state["grant"]
    locked(db, state, current, sealed + " OR " + authority(current, grant),
           "UPDATE effect_owner.authority SET boot=" + literal(current) +
           ",token=" + literal(grant) + ",seal=NULL WHERE id=1;")
    persist(phase="active", pin=grant, boot=current, endpoint=dsn, previous=old)
    return grant


def readiness(db):
    db.execute("BEGIN")
    row = db.execute("SELECT state FROM authority WHERE id=1").fetchone()
    if not row:
        return "HELD missing provider record"
    state = json.loads(row[0])
    if state["phase"] != "active" or state.get("attempt_protocol") != 18:
        return "HELD "+state["phase"]
    os.environ["SYNAPHE_EFFECT_DSN"] = state["endpoint"]
    try:
        # A read-only sample cannot drain or resolve an attempted transaction.
        current = state["boot"]
        verdict = sql("SET bytea_output=hex; SELECT " + evidence(db, state, current) +
                      " FROM effect_owner.authority WHERE boot=" + IDENTITY + " AND " +
                      authority(current, state["pin"]) + ";")
        if verdict in ("idle", "committed"):
            return "READY"
        return "HELD " + (verdict or "provider boot or gate changed")
    except (RuntimeError, ValueError, subprocess.TimeoutExpired, sqlite3.Error, OSError):
        return "HELD provider evidence unavailable"


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("ledger",type=Path)
    parser.add_argument("action",choices=("init","upgrade-v17","recover-assignment","seal","activate","status","readiness","enroll","recover-seal","compact"))
    parser.add_argument("--details",action="store_true",help="show phase, boot, pending operation and generations for status")
    parser.add_argument("--require-ready",action="store_true",help="exit 2 for a held readiness sample")
    parser.add_argument("--previous-binary",type=Path,help="registered previous binary during live enrollment")
    parser.add_argument("--batch",type=int,default=32)
    parser.add_argument("--target",default="")
    parser.add_argument("--binary",default=Path(__file__).parent/"receivers/.build/IndependentReceiver")
    args=parser.parse_args()
    if not args.ledger.exists() and args.action != "init":
        parser.error("existing authority ledger required")
    os.umask(0o077)
    with sqlite3.connect(args.ledger,timeout=60) as db:
        db.execute("PRAGMA synchronous=FULL")
        db.execute("CREATE TABLE IF NOT EXISTS authority(id INTEGER PRIMARY KEY CHECK(id=1),state TEXT NOT NULL)")
        if args.action=="readiness":
            result=readiness(db)
            print(result)
            if args.require_ready and result!="READY":
                raise SystemExit(2)
        elif args.action=="status":
            db.execute("BEGIN")
            state=json.loads(db.execute("SELECT state FROM authority WHERE id=1").fetchone()[0])
            if args.details:
                info={key:state.get(key) for key in ("phase","boot","candidate","attempt_protocol")}
                if state.get("attempt_protocol")==18:
                    generation,=db.execute("SELECT generation FROM head").fetchone()
                    pending=db.execute("SELECT attempt,json_extract(proof,'$[7]') FROM pending").fetchone()
                    info.update(generation=generation+int(bool(pending)),confirmed_generation=generation,
                                pending=dict(zip(("attempt","verb"),pending)) if pending else None)
                print(json.dumps(info,sort_keys=True))
            else:
                print(state["phase"],state["pin"])
        else:
            print(transition(db,args.action,os.environ["SYNAPHE_EFFECT_OWNER"],args.target,args.binary,args.previous_binary,args.batch))

if __name__=="__main__":
    main()
