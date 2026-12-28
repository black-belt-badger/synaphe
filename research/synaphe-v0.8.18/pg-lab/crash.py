"""A stopped worker never returns to Haskell. Observe the actual SIGKILL."""
import signal
import select
import sqlite3
import subprocess as sp
from contextlib import closing
from pathlib import Path
from tempfile import TemporaryDirectory

worker = Path(__file__).resolve().parents[1] / ".build/worker"

def require(ok, message):
    if not ok:
        raise RuntimeError(message)

def kill_at(directory, group, target, point):
    args = [worker, group, "die", target, point]
    with sp.Popen(args, cwd=directory, stdin=sp.PIPE, stdout=sp.PIPE, text=True) as child:
        try:
            require(select.select([child.stdout], [], [], 30)[0], "worker timeout")
            marker = child.stdout.readline().strip()
            require(marker == "BARRIER " + point, (group, target, point, marker))
            child.kill()
            require(child.wait(timeout=10) == -signal.SIGKILL, "expected SIGKILL")
            require(child.stdout.read() == "", "unexpected worker acknowledgement")
        finally:
            if child.poll() is None:
                child.kill()
                child.wait()
def run(directory, *args):
    return sp.run([worker, *args], cwd=directory, text=True, capture_output=False,
                  check=True, timeout=30)

def integrity(directory):
    for file in [*Path(directory).glob("*.sqlite"), *Path(directory).glob("*.continuity")]:
        with closing(sqlite3.connect(file)) as db:
            require(db.execute("PRAGMA integrity_check").fetchall() == [("ok",)], file)
            require(not db.execute("PRAGMA foreign_key_check").fetchall(), file)

def matrix(create, width):
    names = ["start","admit","publish","reserve","local","acquire","begin","finish","recover"]
    for i, name in enumerate(names, 1):
        for point in ["before","after"]:
            with TemporaryDirectory() as directory:
                create(f"cut_{width}_{name}_{point}")
                kill_at(directory, "matrix", name, point)
                run(directory, "matrix", "recover", name, point)
                integrity(directory)
                count = sp.check_output(["psql","-XAtq","-c","select count(*) from synaphe08.receipt"],text=True)
                require(int(count)==i,"unexpected extra or missing receipt")
        print(f"{name:8} SIGKILL before -> absent, applied once | after -> original replayed", flush=True)

def examples(create, width, restart):
    for group, target, points in [
        ("fx","fill",["before","after"]), ("fx","book",["receiver"]),
        ("ai","approval",["before","after"]), ("ai","begin",["before","after"]),
        ("ai","publisher",["receiver"])]:
        for point in points:
            with TemporaryDirectory() as directory:
                create(f"domain_{width}_{group}_{target}_{point}")
                kill_at(directory, group, target, point)
                if width > 1:
                    restart()
                    print("PostgreSQL immediate stop and WAL recovery after worker death",flush=True)
                run(directory, group, "recover", target, point)
                run(directory, group, "verify", target, point)
                integrity(directory)

def race(group, expected, create, width):
    with TemporaryDirectory() as directory:
        create(f"race_{width}_{group}")
        run(directory, "race", group, "setup")
        workers = []
        try:
            for name in ("alice", "bob"):
                p = sp.Popen([worker, "race", group, name], cwd=directory,
                             stdin=sp.PIPE, stdout=sp.PIPE, text=True)
                workers.append(p)
                require(select.select([p.stdout], [], [], 30)[0] and
                        p.stdout.readline().strip() == "READY", "worker failed before gate")
            for p in workers:
                p.stdin.write("go\n")
                p.stdin.flush()
            answers = []
            for p in workers:
                answer, _ = p.communicate(timeout=30)
                require(p.returncode == 0, "racing worker failed")
                answers.append(answer.strip())
            require(sorted(answers) == sorted(expected), answers)
        finally:
            for p in workers:
                if p.poll() is None:
                    p.kill()
                    p.wait()
        run(directory, "race", group, "verify")
        integrity(directory)
        print(f"Two processes, {group}: {', '.join(sorted(answers))}.", flush=True)
