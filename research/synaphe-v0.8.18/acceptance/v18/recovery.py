"""Inject faults only into disposable ledgers and local PostgreSQL databases."""
from contextlib import closing, contextmanager
import hashlib
import json
import os
import signal
import sqlite3
import subprocess as sp
import time

from lab18 import (build, call, control, dbrows, execute, handoff, legacy, owner, packet,
                   pending, pin, provider, query, receipts, rows, rx, standby)


def change(statement, args=()):
    with closing(sqlite3.connect(os.environ["SYNAPHE_EFFECT_LEDGER"])) as db:
        db.execute(statement, args)
        db.commit()


def attempt(host, body, verb, binary=None):
    p = sp.run([binary or rx.binary,"receiver",verb,"after"], cwd=host,
               input=str(list(body)), text=True, capture_output=True, timeout=30)
    assert p.returncode == -signal.SIGKILL and not p.stdout, p.stderr


def compare():
    # A separate oracle uses the legacy ordered arrays. Test each key and the
    # empty-table convention, without keeping any full image in either store.
    image = json.loads(provider("SELECT " + handoff.IMAGE))
    base, proof, digest = dbrows("SELECT base,proof,digest FROM evidence")[0]
    revision, gen, lineage, cells = json.loads(base)
    confirmed = {(rel,k):json.loads(body) for rel,k,body in cells}
    if proof:
        version, aid, prev, successor, origin, boot, grant, verb, data, edits = json.loads(proof)
        assert version == 18 and prev == revision and successor == gen+1 and origin == lineage
        assert grant == os.environ["SYNAPHE_EFFECT_OWNER"] and boot == handoff.boot()
        assert verb and bytes.fromhex(data) and hashlib.sha256(proof.encode()).hexdigest() == digest
        assert provider("SELECT image FROM effect_owner.operation_receipt WHERE attempt="+handoff.literal(aid)) == proof
        assert [tuple(x[:2]) for x in edits] == sorted({tuple(x[:2]) for x in edits})
        for rel, k, old, new in edits:
            assert confirmed.get((rel,k)) == (json.loads(old) if old else None)
            if new is None:
                del confirmed[rel,k]
            else:
                confirmed[rel,k] = json.loads(new)
    expected = {(rel,str(row[key])):row for rel,key,group in
                zip(("account","exposure","decision"),("id","op","business"),image) for row in group or []}
    assert confirmed == expected


@contextmanager
def obligation(family="fx", prior=False):
    with owner(prior=prior) as (host, ledger, source, restart), rx.cluster():
        rx.create("workflow")
        binary = rx.binary
        try:
            if prior:
                rx.binary = legacy
            rx.kill(host, ["die",family,"before"], "before")
            body = packet(host,family)
            assert call(host,"lookup-owner",packet=body) == "PENDING"
        finally:
            rx.binary = binary
        def history():
            return receipts(), rows(host,"host","SELECT * FROM outbound ORDER BY rowid")
        untouched = history()
        yield host, ledger, source, restart, body
        assert untouched == history()


def held(host, body):
    assert control("readiness").startswith("HELD")
    assert call(host,"reconcile").startswith("HELD")
    call(host, "lookup-owner", packet=body, expected=False)
    control("compact", ok=False)


def faults():
    with obligation() as (host, ledger, _, restart, body):
        assert not dbrows("SELECT 1 FROM sqlite_master WHERE name='witness'")
        assert provider("SELECT to_regclass('effect_owner.witness_image') IS NULL") == "t"
        compare()
        original = provider("SELECT "+handoff.IMAGE)
        for stage in ("capture","sqlite"):
            if stage == "capture":
                provider("""CREATE FUNCTION reject_capture() RETURNS trigger LANGUAGE plpgsql AS
                    $$ BEGIN RAISE EXCEPTION 'cut'; END $$;
                    CREATE TRIGGER reject_capture BEFORE INSERT ON effect_owner.operation_receipt
                    FOR EACH ROW EXECUTE FUNCTION reject_capture()""")
            else:
                change("CREATE TRIGGER cut BEFORE INSERT ON pending BEGIN SELECT RAISE(ABORT,'cut'); END")
            assert "cut" in call(host,"receiver","finish","ok",packet=body,expected=False)
            assert pending() is None and provider("SELECT "+handoff.IMAGE) == original
            if stage == "capture":
                provider("DROP TRIGGER reject_capture ON effect_owner.operation_receipt")
            else:
                change("DROP TRIGGER cut")
            compare()
        provider("""CREATE CONSTRAINT TRIGGER abort_commit AFTER INSERT ON effect_owner.decision
            DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION reject_capture()""")
        assert "cut" in call(host,"receiver","finish","ok",packet=body,expected=False)
        aborted = pending()
        assert provider("SELECT "+handoff.IMAGE) == original
        provider("DROP TRIGGER abort_commit ON effect_owner.decision")
        provider("UPDATE effect_owner.account SET clock=7")
        held(host,body)
        provider("UPDATE effect_owner.account SET clock=6")
        assert call(host,"lookup-owner",packet=body) == "PENDING" and not pending()
        assert dbrows("SELECT outcome FROM resolutions WHERE attempt=?", (aborted[1],)) == [("aborted",)]
        compare()
        stale = host / "old.sqlite"
        with closing(sqlite3.connect(ledger)) as db, closing(sqlite3.connect(stale)) as dest:
            db.backup(dest)
        attempt(host,body,"finish")
        proposal = pending()
        assert proposal[1] != aborted[1] and proposal[2:4] == aborted[2:4]
        assert [x[0] for x in proposal[9]] == ["account","decision"]
        assert json.loads(proposal[9][0][3])["bookings"] == 1
        compare()
        os.environ["SYNAPHE_EFFECT_LEDGER"] = str(stale)
        held(host,body)
        os.environ["SYNAPHE_EFFECT_LEDGER"] = str(ledger)
        proof, digest = dbrows("SELECT proof,digest FROM pending")[0]
        key = handoff.literal(proposal[1])
        provider("UPDATE effect_owner.exposure SET body=body||'00'::bytea WHERE business LIKE 'reserve/%'")
        held(host,body)
        control("seal",ok=False)
        assert control("status").split()[0]=="active" and pending()==proposal
        provider("UPDATE effect_owner.exposure SET body=substring(body FOR length(body)-2) WHERE business LIKE 'reserve/%'")
        assert control("readiness") == "READY"
        provider("UPDATE effect_owner.operation_receipt SET image='bad' WHERE attempt="+key)
        held(host,body)
        provider("UPDATE effect_owner.operation_receipt SET image="+handoff.literal(proof)+" WHERE attempt="+key)
        # Recalculate digests and alter both copies for structural negatives.
        for index, value in [(0,19),(2,"stale"),(3,99),(4,"other"),(5,"new"),(6,"wrong"),
                             (9,proposal[9][::-1]), (9,proposal[9][:1]), (9,proposal[9]*2)]:
            edited = proposal.copy()
            edited[index] = value
            broken = provider("SELECT "+handoff.literal(json.dumps(edited))+"::jsonb::text")
            change("UPDATE pending SET proof=?,digest=?", (broken,hashlib.sha256(broken.encode()).hexdigest()))
            provider("UPDATE effect_owner.operation_receipt SET image="+handoff.literal(broken)+" WHERE attempt="+key)
            held(host,body)
        for index in (1,7,8):
            edited = proposal.copy()
            edited[index] = aborted[1] if index == 1 else "changed"
            change("UPDATE pending SET proof=?", (json.dumps(edited),))
            held(host,body)
        change("UPDATE pending SET proof=?,digest=?", (proof,digest))
        provider("UPDATE effect_owner.operation_receipt SET image="+handoff.literal(proof)+" WHERE attempt="+key)
        change("CREATE TRIGGER cut BEFORE DELETE ON pending BEGIN SELECT RAISE(ABORT,'cut'); END")
        call(host,"lookup-owner",packet=body,expected=False)
        assert pending() == proposal
        compare()
        change("DROP TRIGGER cut")
        restart()
        assert call(host,"reconcile").startswith("HELD")
        boot = handoff.boot()
        assert control("recover-seal",boot) == "SEALED"
        pin(control("activate",boot))
        answer = call(host,"lookup-owner",packet=body)
        assert answer != "PENDING" and not pending()
        assert call(host,"receiver","finish","ok",packet=body) == answer
        compare()
        assert call(host,"lookup-owner",packet=body) == answer
        compare()
        assert provider("SELECT bookings FROM effect_owner.account") == "2"
        branches = dbrows("SELECT attempt,outcome FROM history18 WHERE generation=? ORDER BY rowid", (proposal[3],))
        assert branches == [(aborted[1],"aborted"),(proposal[1],"committed")]
        print("PASS capture, both SQLite transactions, proven abort, reused generation, stale ledger, drift, malformed edits, coalesced finish, restart")


def uncertain(mode):
    with obligation("ai") as (host, ledger, _, restart, body):
        if mode == "missing":
            attempt(host, body, "tool")
            compare()
            provider("DELETE FROM effect_owner.operation_receipt")
            held(host,body)
            restart()
        else:
            provider("""CREATE FUNCTION stall() RETURNS trigger LANGUAGE plpgsql AS
              $$ BEGIN PERFORM pg_sleep(60); RETURN NULL; END $$;
              CREATE CONSTRAINT TRIGGER deferred_cut AFTER INSERT ON effect_owner.decision
              DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION stall()""")
            with sp.Popen([rx.binary,"receiver","tool","after"], text=True, cwd=host, stdin=sp.PIPE,
                          stdout=sp.PIPE, stderr=sp.PIPE) as worker:
                worker.stdin.write(str(list(body)))
                worker.stdin.close()
                deadline = time.monotonic()+15
                while provider("SELECT count(*) FROM pg_stat_activity WHERE wait_event='PgSleep'") != "1":
                    if time.monotonic()>deadline or worker.poll() is not None:
                        raise TimeoutError("deferred commit")
                    time.sleep(.025)
                assert pending() and provider("SELECT count(*) FROM effect_owner.decision") == "0"
                assert control("readiness").startswith("HELD")
                restart()
                assert worker.wait(timeout=20) and not worker.stdout.read()
        snapshot = pending()
        assert snapshot
        for _ in range(2):
            boot = handoff.boot()
            control("recover-seal",boot,ok=False)
            control("activate",boot,ok=False)
            assert call(host,"recover","ai","after","ok","inquiry").endswith("CustodyUnavailable")
            assert pending() == snapshot
            restart()
        print("PASS",mode,"two uncertain boots held, unchanged delivery obligations and no resend")


def drain():
    # Keep COMMIT in progress after SQLite has released its writer. An inquiry
    # must hold that writer while waiting for the PostgreSQL gate.
    with obligation("ai") as (host, ledger, source, _, body):
        provider("""CREATE FUNCTION pause_commit() RETURNS trigger LANGUAGE plpgsql AS
          $$ BEGIN PERFORM pg_advisory_xact_lock(1808); RETURN NULL; END $$;
          CREATE CONSTRAINT TRIGGER hold_commit AFTER INSERT ON effect_owner.decision
          DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION pause_commit()""")
        def wait_until(condition):
            deadline = time.monotonic()+15
            while provider("SELECT count(*) FROM pg_locks WHERE "+condition)=="0":
                if time.monotonic()>deadline:
                    raise TimeoutError(condition)
                time.sleep(.025)
        with sp.Popen(["psql","-XAtq","-v","ON_ERROR_STOP=1","-d",source],
                      text=True,stdin=sp.PIPE,stdout=sp.DEVNULL) as locker:
            locker.stdin.write("SELECT pg_advisory_lock(1808);\n")
            locker.stdin.flush()
            wait_until("locktype='advisory' AND granted")
            with sp.Popen([rx.binary,"receiver","tool","after"], text=True, cwd=host,
                          stdin=sp.PIPE,stdout=sp.PIPE) as delivery:
                delivery.stdin.write(str(list(body)))
                delivery.stdin.close()
                wait_until("locktype='advisory' AND NOT granted")
                staged = pending()
                assert staged and control("readiness").startswith("HELD")
                with sp.Popen([rx.binary,"lookup-owner"], text=True, cwd=host,
                              stdin=sp.PIPE,stdout=sp.PIPE) as inquiry:
                    inquiry.stdin.write(str(list(body)))
                    inquiry.stdin.close()
                    try:
                        wait_until("locktype='transactionid' AND NOT granted")
                        with closing(sqlite3.connect(ledger,timeout=0)) as db:
                            try:
                                db.execute("BEGIN IMMEDIATE")
                            except sqlite3.OperationalError as error:
                                assert error.sqlite_errorcode==sqlite3.SQLITE_BUSY
                            else:
                                raise AssertionError("inquiry did not hold the SQLite writer")
                        assert inquiry.poll() is None and pending()==staged
                    finally:
                        locker.stdin.close()
                        assert locker.wait(timeout=10)==0
                    assert delivery.wait(timeout=15)==-signal.SIGKILL and not delivery.stdout.read()
                    assert inquiry.wait(timeout=15)==0
                    answer = inquiry.stdout.read().strip()
                    assert answer and answer!="PENDING" and not pending()
                    assert answer==call(host,"lookup-owner",packet=body)
                    compare()
        print("PASS SQLite writer before provider gate, drained live commit and exact inquiry")


def migration():
    with obligation("ai",prior=True) as (host, ledger, _, _, body):
        attempt(host, body, "tool", legacy)
        original = provider("SELECT "+handoff.IMAGE)
        assert dbrows("SELECT proposed FROM pending") == [(original,)]
        args = ("--previous-binary",legacy)
        provider("UPDATE effect_owner.account SET clock=7")
        control("upgrade-v17",ok=False,extra=args)
        assert dbrows("SELECT proposed FROM pending") == [(original,)]
        provider("UPDATE effect_owner.account SET clock=6")
        grant = control("upgrade-v17",extra=args)
        assert control("upgrade-v17",extra=args) == grant
        pin(grant)
        compare()
        assert not pending() and not dbrows("SELECT 1 FROM sqlite_master WHERE name='witness'")
        answer = call(host,"lookup-owner",packet=body)
        assert answer != "PENDING" and call(host,"receiver","delayed","ok",packet=body) == answer
        assert not pending() and provider("SELECT "+handoff.IMAGE) == original
        assert json.loads(control("compact"))["removed"] == 2
        print("PASS v17 registered executable, legacy pending held on drift then resolved before checkpoint, exact no-op")


if __name__ == "__main__":
    faults()
    drain()
    for reason in ("missing","interrupted"):
        uncertain(reason)
    migration()
