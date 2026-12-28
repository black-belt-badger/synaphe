"""Private socket-only fixtures for the enrolled owner and workflow."""
from contextlib import contextmanager, closing
import json
import os
from pathlib import Path
import sqlite3
import subprocess as sp
import sys
import tempfile

if not __debug__:
    raise RuntimeError("Enable assertions")
root = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(root / "recovery/receivers"))
from transfer import call, decisions, execute, handoff, packet, query, receipts, rows, rx, standby

build = root / "acceptance/v18/.build"
oracle = Path(os.environ.get("SYNAPHE_BASE", root.parent)) / "synaphe-v0.8.17"
legacy = oracle / "recovery/receivers/.build/IndependentReceiver"


def control(action, target="", *, ok=True, prior=False, extra=()):
    script = (oracle if prior else root) / "recovery/handoff.py"
    p = sp.run([sys.executable, "-B", script, os.environ["SYNAPHE_EFFECT_LEDGER"],
                action, "--target", target, *extra], text=True, capture_output=True, timeout=60)
    assert (p.returncode == 0) == ok, (action, p.stdout, p.stderr)
    return (p.stdout if ok else p.stderr).strip()


def dbrows(statement, args=()):
    with closing(sqlite3.connect(os.environ["SYNAPHE_EFFECT_LEDGER"])) as db:
        return db.execute(statement, args).fetchall()


def provider(statement):
    return query(os.environ["SYNAPHE_EFFECT_DSN"], statement)


def pending():
    items = dbrows("SELECT proof FROM pending")
    return json.loads(items[0][0]) if items else None


def pin(value):
    os.environ["SYNAPHE_EFFECT_OWNER"] = value


@contextmanager
def owner(prior=False, enroll=True):
    with tempfile.TemporaryDirectory() as work, rx.cluster() as restart:
        host = Path(work)
        rx.create("provider")
        ledger = host / "ledger.sqlite"
        dsn = "host=" + os.environ["PGHOST"] + " dbname=provider"
        os.environ.update(SYNAPHE_EFFECT_DSN=dsn, SYNAPHE_EFFECT_LEDGER=str(ledger))
        binary = legacy if prior else rx.binary
        pin(sp.check_output([binary,"install-owner"], text=True).strip())
        control("init", prior=prior)
        if enroll:
            pin(control("enroll", prior=prior))
        yield host, ledger, dsn, restart


if __name__ == "__main__":
    with owner() as (host, ledger, dsn, restart):
        print(control("readiness"))
        execute(build/"Growth","reserve","1","3")
        print(control("compact"))
        print(control("seal"))
        restart()
        pin(control("activate",handoff.boot()))
        print(control("readiness"))
