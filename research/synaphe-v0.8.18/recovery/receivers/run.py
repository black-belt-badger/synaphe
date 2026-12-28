"""Private, disposable PG cluster and per-case host/receiver SQLite files."""
from contextlib import closing
import os
from pathlib import Path
import select
import signal
import sqlite3
import subprocess as sp
import sys
import tempfile

here = Path(__file__).resolve().parent
release = here.parents[1]
pgbin = here.parents[2] / "v0.8-postgresql-design/.build/pg/usr/lib/postgresql/17/bin"
os.environ["PATH"] = str(pgbin) + os.pathsep + os.environ["PATH"]
sys.dont_write_bytecode = True
sys.path.insert(0, str(release / "pg-lab"))
from lab import cluster, create, sql
from crash import require, integrity
os.chdir(here)
binary = here / ".build/Receiver"


def kill(directory, args, marker):
    with sp.Popen([binary, *args], cwd=directory, stdin=sp.PIPE, stdout=sp.PIPE, text=True) as p:
        try:
            require(select.select([p.stdout], [], [], 40)[0], "worker timeout")
            line = p.stdout.readline().strip()
            if line.startswith("reopen intents="):
                print(line)
                line = p.stdout.readline().strip()
            require(line == "BARRIER " + marker, (args, line))
            p.kill()
            require(p.wait(timeout=10) == -signal.SIGKILL, "missing worker death")
            require(p.stdout.read() == "", "unexpected reply")
            if binary.name=="IndependentReceiver":
                print("Independent workflow interrupted at",marker)
            else:
                print("receiver SIGKILL", marker, "SQLite commit, worker SIGKILL before reply")
        finally:
            if p.poll() is None:
                p.kill()
                p.wait()


def run(directory, *args):
    sp.run([binary, *args], cwd=directory, timeout=60, check=True)


def check(directory, family, cut, settle):
    integrity(directory)
    with closing(sqlite3.connect(directory / "host.sqlite")) as c:
        submissions = c.execute("SELECT COUNT(*) FROM intents").fetchone()[0]
        require(submissions == int(sql("SELECT COUNT(*) FROM synaphe08.receipt")), "intent coverage")
        sends = c.execute("SELECT label,count(*),count(DISTINCT packet) FROM outbound GROUP BY label ORDER BY label").fetchall()
        expected = [("finish", 2, 1), ("order", 1, 1), ("reserve", 1, 1)] if family == "fx" else [("model", 1, 1), ("tool", 1, 1)]
        require(sends == expected, ("dispatch drift", sends))
    with closing(sqlite3.connect(directory / "receiver.sqlite")) as c:
        actions = c.execute("SELECT verb FROM actions ORDER BY rowid").fetchall()
        verbs = [r[0] for r in actions]
        if family == "fx":
            expected = ["reserve", "order", "finish"] + (["finish"] if cut == "after" else [])
            require(c.execute("SELECT COUNT(DISTINCT answer) FROM actions WHERE verb='finish'").fetchone()[0] == 1, "booking drift")
        else:
            expected = (["tool"] if cut == "after" else []) + ["settle"] * (2 if settle == "after" else 1)
            if cut == "before":
                expected.append("delayed")
            require(c.execute("SELECT COUNT(DISTINCT answer) FROM actions").fetchone()[0] == 1, "proof drift")
        require(verbs == expected, ("wrong receiver decisions", verbs, expected))
        require(not c.execute("SELECT operation FROM actions GROUP BY operation HAVING COUNT(DISTINCT body)>1").fetchall(), "body drift")
        print("verified host sends", sends, "receiver commits", verbs, "SQLite integrity and PG receipt coverage OK")


if __name__ == "__main__":
    require(sys.argv[1:] in ([], ["--plain"]), "usage: run.py [--plain]")
    mode = "plain" if sys.argv[1:] else "handover"
    print("First recovery mode", mode)
    os.environ["SYNAPHE_TEST_JOURNALS"] = "8"
    with cluster() as restart:
        cases = [(family, cut, "ok") for family in ("fx", "ai") for cut in ("before", "after")]
        cases += [("ai", "before", "after"), ("ai", "after", "after")]
        for n, (family, cut, settle) in enumerate(cases, 1):
            print(f"\nCase {n} {family} cut={cut} settlement={settle}")
            create(f"rx_{n}")
            with tempfile.TemporaryDirectory(dir=here / ".build", prefix="rx-") as tmp:
                directory = Path(tmp)
                kill(directory, ["die", family, cut], cut)
                restart()
                if settle != "ok":
                    kill(directory, ["recover", family, cut, settle, mode], settle)
                    restart()
                run(directory, "recover", family, cut, "ok", "again" if settle != "ok" else mode)
                restart()
                run(directory, "verify", family, cut)
                check(directory, family, cut, settle)
        print(f"\nPassed {len(cases)} cases, 8 receiver kills, 8 worker kills, 14 immediate PG restarts.")
        # The custodian stays current when either operational store is lost.
        for family in ("fx","ai"):
            print(f"\nInterrupted {family} with independently stale or unavailable evidence")
            create("lost_"+family)
            with tempfile.TemporaryDirectory(dir=here/".build",prefix="hold-") as tmp:
                directory=Path(tmp)
                kill(directory,["die",family,"after"],"after")
                restart()
                run(directory,"witness",family)
                db=directory/"receiver.sqlite"
                trusted=directory/"custody.sqlite"
                intent=directory/"host.sqlite"
                with closing(sqlite3.connect(intent)) as host:
                    packet=host.execute("SELECT packet FROM outbound WHERE label=?",("finish" if family=="fx" else "tool",)).fetchone()[0]
                    before=host.execute("SELECT count(*) FROM outbound").fetchone()[0]
                receipts=sql("SELECT count(*) FROM synaphe08.receipt")
                def held(cause,recovery="again"):
                    run(directory,"hold",family,recovery)
                    require(sql("SELECT count(*) FROM synaphe08.receipt")==receipts,"new command during hold")
                    with closing(sqlite3.connect(intent)) as host:
                        require(host.execute("SELECT count(*) FROM outbound").fetchone()[0]==before,"resent")
                    # An in-flight copy bypasses the worker, reaching the receiver independently.
                    verb="finish" if family=="fx" else "delayed"
                    result=sp.run([binary,"receiver",verb,"ok"],cwd=directory,input=str(list(packet)),capture_output=True,text=True,timeout=20)
                    require(result.returncode!=0 and "receiver continuity unavailable" in result.stderr, result.stderr)
                    print("BLOCKED",family,cause,"including delayed packet")
                db.rename(directory/"current.sqlite")
                (directory/"prior.sqlite").rename(db)
                held("stale receiver",mode)
                db.rename(directory/"stale.sqlite")
                (directory/"current.sqlite").rename(db)
                with closing(sqlite3.connect(trusted)) as c:
                    c.execute("UPDATE identity SET current=0")
                    c.commit()
                held("expired witness")
                with closing(sqlite3.connect(trusted)) as c:
                    c.execute("UPDATE identity SET current=1")
                    c.commit()
                with closing(sqlite3.connect(intent)) as c:
                    c.execute("VACUUM INTO ?",(str(directory/"intact.sqlite"),))
                    c.execute("DELETE FROM intents WHERE rowid=(SELECT max(rowid) FROM intents)")
                    c.commit()
                held("lost host intent")
                intent.rename(directory/"lost.sqlite")
                (directory/"intact.sqlite").rename(intent)
                trusted.rename(directory/"intact-custody.sqlite")
                held("missing witness")
                trusted.rename(directory/"empty.sqlite")
                (directory/"intact-custody.sqlite").rename(trusted)
                with closing(sqlite3.connect(db)) as c:
                    c.execute("VACUUM INTO ?",(str(directory/"intact-receiver.sqlite"),))
                    if family=="ai":
                        c.execute("UPDATE publisher SET proof=NULL,writes=0,calls=0")
                    else:
                        c.execute("UPDATE budget SET book_calls=0")
                    c.commit()
                held("partial business restore")
                db.rename(directory/"partial.sqlite")
                (directory/"intact-receiver.sqlite").rename(db)
                restart()
                run(directory,"recover",family,"after","ok","plain")
                run(directory,"verify",family,"after")
                check(directory,family,"after","ok")
        print("PASS 6 interruptions and 10 continuity holds with independent packet checks, then both recoveries")
