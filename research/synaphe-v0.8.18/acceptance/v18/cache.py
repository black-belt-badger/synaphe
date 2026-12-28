"""Serial, seeded comparisons. Each invocation gets a clean copy of the same counters."""
import ast
import json
import os
from pathlib import Path
import subprocess as sp
import sys
import tempfile
import time

if not __debug__:
    raise RuntimeError("Enable assertions")
root = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(root / "multi"))
import db

edge = 1883264
fit = 2034856
limits = (edge-1, edge+7, edge+2560, 1963264, fit-2561, fit-2560, fit-1, fit)
oracle = Path(os.environ.get("SYNAPHE_BASE", root.parent))
review = oracle / "v0.8.17-review/cache/.build"
probes = {
    "release": oracle / "synaphe-v0.8.17/acceptance/v17/cache/.build/Probe",
    "single": review / "single/Probe",
    "cold": review / "group/Probe",
    "v18": root / "acceptance/v17/cache/.build/Probe",
}


def cases():
    for reads in (16, 64, 8, 24):
        for cap in (edge, edge+8):
            for order in (reads, -reads):
                yield "equal", order, cap
    for limit in limits:
        yield "equal", 16, limit
    for reads in (8, 16, 24, 64):
        for sign in (1, -1):
            yield "uneven", sign*reads, None


def trial(work, policy, fixture, reads, cap, limiter):
    os.environ["PGDATABASE"] = "postgres"
    db.sql("CREATE DATABASE active TEMPLATE " + fixture)
    db.create("shadow")
    os.environ["PGDATABASE"] = "active"
    stats = work / "rts"
    start = time.monotonic()
    log = sp.check_output([probes[policy], "active", limiter, str(cap), "background",
                           str(reads//2), "+RTS", "-t"+str(stats), "--machine-readable", "-RTS"],
                          cwd=work, text=True, timeout=120)
    elapsed = round(time.monotonic()-start, 4)
    heap = int(dict(ast.literal_eval(stats.read_text().split("\n", 1)[1]))["max_live_bytes"])
    assert "one charge of 110300 cents. AI Done, one publication, no resend. Recovered 41 intents." in log
    phases = {}
    for line in log.splitlines():
        if line.startswith("WORK IntentsResolved "):
            worker = int(line.split()[-1])
        if line.startswith("PHASE "):
            _, cycle, phase, first, late, total, raw = line.split()
            vector = ast.literal_eval(raw)
            assert [sum(vector[:4]),sum(vector[4:]),sum(vector)] == list(map(int,(first,late,total)))
            assert len(vector) == (16 if phase == "mixed" else abs(reads))
            phases[cycle+phase] = vector
    assert len(phases) == 9
    copies = worker + sum(map(sum, phases.values()))
    print("TRIAL", json.dumps(dict(policy=policy, fixture=fixture, limit=limiter, cap=cap,
          reads=reads, seconds=elapsed, max_live=heap, worker=worker, copies=copies,
          mixed=sum(phases["1mixed"]), phases=phases), separators=(",",":")), flush=True)
    os.environ["PGDATABASE"] = "postgres"
    db.sql("DROP DATABASE active")
    db.sql("DROP DATABASE shadow")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        db.build = db.seeds = Path(tmp)
        (db.build / "MultiFixture").symlink_to(root / "multi/.build/MultiFixture")
        with db.cluster():
            db.stage([128, 128])
            db.install("equal", [128, 128], 4)
            db.install("uneven", [128, 53], 4)
            varied = db.sql("SELECT count(DISTINCT octet_length(body)) FROM synaphe08.receipt")
            assert int(varied) > 2
            uneven = int(db.sql("SELECT sum(octet_length(body))*8 FROM synaphe08.receipt"))
            print("SHAPES", varied, uneven)
            for fixture, reads, limit in cases():
                for limiter in ("handle", "process"):
                    for policy in sys.argv[1:] or probes:
                        trial(db.build, policy, fixture, reads, limit or uneven, limiter)
    print("PASS serial comparison complete")
