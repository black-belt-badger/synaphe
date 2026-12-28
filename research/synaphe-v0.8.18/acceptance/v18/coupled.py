"""One real loss, batch, physical transfer and demand reversal per workflow history."""
from contextlib import closing
import os
import select
import sqlite3
import subprocess as sp
import sys
import time

from lab18 import (build, control, dbrows, decisions, execute, handoff, json, owner, pending,
                   pin, provider, query, receipts, root, rx, standby)


def switch(host, ledger, source):
    attempt = pending()
    assert attempt[7] == "finish" and [row[0] for row in attempt[9]] == ["account","decision"]
    assert provider("SELECT bookings FROM effect_owner.account") == "1"
    original = decisions(source)
    assert len(original.splitlines()) == 4
    before = receipts()
    retired = 0
    while True:
        batch = json.loads(control("compact", extra=("--batch","3")))
        assert batch["pending"] == 1 and pending() == attempt
        if not batch["batch_eligible"]:
            break
        retired += batch["removed"]
    assert retired >= 7 and provider("SELECT attempt FROM effect_owner.operation_receipt") == attempt[1]
    with standby(source, True) as (candidate, ctl):
        assert control("seal") == "SEALED"
        assert not pending() and receipts() == before
        mark = provider("SELECT pg_current_wal_flush_lsn()")
        deadline = time.monotonic() + 30
        while query(candidate, f"SELECT pg_last_wal_replay_lsn()>='{mark}'::pg_lsn") != "t":
            if time.monotonic() >= deadline:
                raise TimeoutError("standby replay")
            time.sleep(.025)
        restored = host / "restored.sqlite"
        with closing(sqlite3.connect(ledger)) as db, closing(sqlite3.connect(restored)) as dest:
            db.backup(dest)
        execute(*ctl, "promote", stdout=sp.DEVNULL)
        os.environ.update(SYNAPHE_EFFECT_LEDGER=str(restored), SYNAPHE_EFFECT_DSN=candidate)
        boot = handoff.boot()
        grant = control("activate", boot)
        assert grant == control("activate", boot)
        pin(grant)
        assert control("readiness") == "READY" and decisions(candidate) == original
        assert receipts() == before
        yield candidate, restored, grant
        assert decisions(candidate) == original and decisions(source) == original
        assert provider("SELECT bookings FROM effect_owner.account") == "2"
        assert json.loads(control("compact"))["removed"] == 2
        assert provider("SELECT count(*) FROM effect_owner.operation_receipt") == "0"
        assert not pending() and dbrows("SELECT count(*) FROM resolutions") == [(retired+2,)]
        print("PASS pending finish, retired", retired, "promoted current seal, original proofs, no resend")


def trial(tick, mode, pressure):
    width = {"8":"2", "9":"4", "10":"8"}[tick]
    print("CASE", tick, mode, pressure, flush=True)
    with owner() as (host, ledger, dsn, _), rx.cluster() as restart:
        rx.create("workflow")
        for folder in ("branches", "v17"):
            for path in (root / "acceptance" / folder / "golden").iterdir():
                (host / path.name).symlink_to(path)
        with sp.Popen([build/"Coupled",tick,mode,pressure,width,rx.binary], cwd=host,
                      text=True, stdin=sp.PIPE, stdout=sp.PIPE) as worker:
            try:
                assert select.select([worker.stdout],[],[],90)[0]
                line = worker.stdout.readline().strip()
                assert line == "PENDING finish", line
                for candidate, restored, grant in switch(host, ledger, dsn):
                    output, _ = worker.communicate(f"{candidate}\n{restored}\n{grant}\n", timeout=150)
                    assert worker.returncode == 0 and output.startswith("PASS coupled"), output
                    print(output.strip())
                count = 41 if tick == "8" else 42
                assert rx.sql("SELECT count(*) FROM synaphe08.receipt WHERE rid IS NULL OR rid<=2") == str(count)
                assert rx.sql("SELECT count(DISTINCT lane) FROM synaphe08.receipt") == width
                stable = receipts()
                restart()
                assert receipts() == stable
                print("PASS ordered", count, "business receipts plus both counters after restart", flush=True)
            finally:
                if worker.poll() is None:
                    worker.kill()


if __name__ == "__main__":
    for tick in sys.argv[1:] or ("8","9","10"):
        for mode in ("normal","release","refuse","both"):
            for pressure in ("handle","process"):
                trial(tick, mode, pressure)
