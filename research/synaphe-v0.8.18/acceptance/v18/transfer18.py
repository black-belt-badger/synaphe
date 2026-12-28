"""Stop where independent and provider commits cannot be made atomic."""
from contextlib import closing
import json
import os
import sqlite3

from lab18 import (build, call, control, dbrows, execute, handoff, owner, pin, provider,
                   query, rx, standby)
from recovery import compare


class LostCommit(sqlite3.Connection):
    """Disconnect after PostgreSQL commits, just before local confirmation."""
    cut = None

    def commit(self):
        state = json.loads(self.execute("SELECT state FROM authority").fetchone()[0])
        if state["phase"] == self.cut:
            raise InterruptedError(self.cut)
        super().commit()


def interrupted(ledger, action, phase, target=""):
    with closing(sqlite3.connect(ledger,factory=LostCommit)) as db:
        db.cut = phase
        try:
            handoff.transition(db, action, os.environ["SYNAPHE_EFFECT_OWNER"], target, rx.binary)
        except InterruptedError as exc:
            assert exc.args == (phase,)
        else:
            raise AssertionError("missed interruption")


def exercise():
    with owner(enroll=False) as (host, ledger, source, restart):
        provider("UPDATE effect_owner.account SET clock=7")
        control("enroll",ok=False)
        assert not dbrows("SELECT 1 FROM sqlite_master WHERE name='head'")
        provider("UPDATE effect_owner.account SET clock=6")
        interrupted(ledger,"enroll","active")
        assert not dbrows("SELECT 1 FROM sqlite_master WHERE name='head'")
        assert call(host,"reconcile").startswith("HELD")
        pin(control("enroll"))
        compare()
        assert provider("SELECT count(*) FROM effect_owner.operation_receipt") == "0"
        execute(build/"Growth","register","1","5")
        compare()
        key, = dbrows("SELECT attempt FROM retirement ORDER BY rowid LIMIT 1")[0]
        provider("UPDATE effect_owner.operation_receipt SET token='conflict' WHERE attempt="+handoff.literal(key))
        control("compact",ok=False)
        assert provider("SELECT count(*) FROM effect_owner.operation_receipt") == "5"
        provider("UPDATE effect_owner.operation_receipt SET token=(SELECT token FROM effect_owner.authority)")
        interrupted(ledger,"compact","active")
        assert provider("SELECT count(*) FROM effect_owner.operation_receipt") == "0"
        assert dbrows("SELECT count(*) FROM retirement") == [(5,)]
        assert json.loads(control("compact")) == dict(batch_eligible=5,removed=0,image_bytes=0,pending=0)
        assert dbrows("SELECT count(*) FROM resolutions") == [(5,)]
        with standby(source,False) as (old, ctl):
            # A stale physical copy has the right lineage but no later binding or seal.
            execute(build/"Growth","register","6","6")
            interrupted(ledger,"seal","sealed")
            marker = provider("SELECT seal FROM effect_owner.authority")
            assert marker and control("seal") == "SEALED"
            assert provider("SELECT seal FROM effect_owner.authority") == marker
            execute(*ctl,"promote")
            os.environ["SYNAPHE_EFFECT_DSN"] = old
            control("activate",handoff.boot(),ok=False)
            query(old,"UPDATE effect_owner.authority SET seal="+handoff.literal(marker))
            control("activate",handoff.boot(),ok=False)
            os.environ["SYNAPHE_EFFECT_DSN"] = source
        restart()
        target = handoff.boot()
        interrupted(ledger,"activate","assigned",target)
        interrupted(ledger,"activate","active",target)
        assert call(host,"reconcile").startswith("HELD")
        provider("UPDATE effect_owner.account SET clock=7")
        control("activate",target,ok=False)
        provider("UPDATE effect_owner.account SET clock=6")
        restart()
        target = handoff.boot()
        interrupted(ledger,"recover-assignment","sealed",target)
        assert control("recover-assignment",target) == "SEALED"
        assert control("recover-assignment",target) == "SEALED"
        pin(control("activate",target))
        assert control("readiness") == "READY"
        compare()
        print("PASS interrupted checkpoint, conflicting batch, lost retirement and seal, stale promotion, assignment drift, restarted assignment")


def deletion():
    # A test-only trigger deletes a different key while the real owner records
    # a new binding. PostgreSQL must produce an ordered delete + insert pair.
    with owner():
        execute(build/"Growth","register","1","1")
        provider("""CREATE TABLE public.saved AS SELECT * FROM effect_owner.exposure;
          CREATE FUNCTION rotate() RETURNS trigger LANGUAGE plpgsql AS $$
          BEGIN
            DELETE FROM effect_owner.exposure WHERE op<>NEW.op;
            RETURN NULL;
          END $$;
          CREATE TRIGGER rotate AFTER INSERT ON effect_owner.exposure
          FOR EACH ROW EXECUTE FUNCTION rotate()""")
        execute(build/"Growth","register","2","2")
        compare()
        edits = json.loads(provider("SELECT image FROM effect_owner.operation_receipt JOIN effect_owner.tip ON attempt=revision"))[9]
        assert len(edits)==2 and edits[0][3] is None and edits[1][2] is None
        before = dbrows("SELECT revision,generation FROM head")
        execute(build/"Growth","register","2","2")
        assert dbrows("SELECT revision,generation FROM head") == before
        compare()
        print("PASS net deletion and insertion, repeat registration leaves tip unchanged")


if __name__ == "__main__":
    exercise()
    deletion()
