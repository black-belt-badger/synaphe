"""Verify the complete v18 observations, including failed-admission costs."""
from pathlib import Path
import hashlib
import json
import subprocess as sp
import sys

if not __debug__:
    raise RuntimeError("Enable assertions")
root = Path(__file__).resolve().parents[1]
folder = Path(sys.argv[1]).resolve() if len(sys.argv)>1 else root/"evidence/v18"


def log(name):
    return (folder/(name+".log")).read_text()


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def manifest():
    for line in (root/"SHA256SUMS").read_text().splitlines():
        expected,name = line.split("  ",1)
        assert digest(root/name)==expected, name
    for line in (root/"SDISTS").read_text().splitlines():
        expected,name = line.split("  ",1)
        assert digest(root.parent/name)==expected, name
    print("PASS release files and four source distributions")


def cache():
    names = ("release","single","cold","v18")
    limits = ("handle","process")
    reads = (8,-8,16,-16,24,-24,64,-64)
    cases = [(cap,n) for cap in (1883264,1883272,1331776) for n in reads]
    cases += [(cap,16) for cap in (1883263,1883271,1885824,1963264,2032295,2032296,2034855,2034856)]
    data = {}
    raw = log("cache")
    assert raw.rstrip().endswith("PASS serial comparison complete")
    for line in raw.splitlines():
        if not line.startswith("TRIAL "):
            continue
        row = json.loads(line[6:])
        n,cap = row["reads"],row["cap"]
        key = cap,n,row["policy"],row["limit"]
        assert key not in data and row["seconds"]>0 and row["max_live"]>0
        assert row["fixture"]==("uneven" if cap==1331776 else "equal")
        phases = row["phases"]
        order = ["business","counters"] if n>0 else ["counters","business"]
        assert list(phases)==[c+p for c in "123" for p in order+["mixed"]]
        for phase,vec in phases.items():
            assert min(vec)>=0 and len(vec)==(16 if phase.endswith("mixed") else abs(n))
            if len(vec)==64 and row["policy"]=="v18":
                assert not any(vec[-32:]), (key,phase)
        assert row["copies"]==row["worker"]+sum(map(sum,phases.values()))
        assert row["mixed"]==sum(phases["1mixed"])
        if cap in (1883264,1883272) and row["policy"]=="v18":
            assert row["worker"]==32
            if abs(n)==16:
                assert row["mixed"]<=164 and row["copies"]<=1724
        if cap==2034856:
            assert row["copies"]==0
        data[key] = row
    assert set(data)=={(cap,n,p,l) for cap,n in cases for p in names for l in limits}
    print("bytes signed_reads release single cold v18 change_vs_release")
    for cap,n in cases:
        for name in names:
            left,right = [data[cap,n,name,l] for l in limits]
            assert left["phases"]==right["phases"] and left["worker"]==right["worker"]
        copies = [data[cap,n,name,"handle"]["copies"] for name in names]
        print(cap,n,*copies,copies[-1]-copies[0])
    rotated = log("rotation")
    assert rotated.count("PASS 405 receipts")==8
    for policy in names:
        for limiter in limits:
            block = rotated.split(f"CASE {policy} {limiter} 1331776\n")[1].split("PASS 405")[0]
            assert [int(r.split()[2]) for r in block.splitlines() if r.startswith("ROTATE ")]==[8,16,24,64]
    assert log("handles").count("PASS identical placements and copies")==3
    assert log("contention").count("PASS confirmed workflow receipt histories")==2
    assert log("edge").count("PASS 555 receipts")==18
    print("PASS AC-3 serial policy matrix, rotation, exact fits and restart controls")


def recovery():
    for name in ("capture, both SQLite","SQLite writer before provider gate","missing two uncertain","interrupted two uncertain","v17 registered"):
        assert "PASS "+name in log("recovery")
    for name in ("interrupted checkpoint", "net deletion"):
        assert "PASS "+name in log("transfer18")
    for name in ("finish 7","tool 2","settle 2"):
        assert "all proposals and confirmations "+name in log("rollout")
    meter = log("measure")
    assert meter.count("PASS ")==2 and meter.count("LOCK ")==560
    for kind,count in (("register",256),("reserve",128)):
        assert f"PASS {kind} {count} complete inventory on restart" in meter
        assert f"POINT {kind} {count} 256 " in meter
        assert f"VACUUM {kind} " in meter
        for label in ["checkpoint","retirement","restart",*range(8,count+1,8)]:
            row = meter.split(f"IO {kind} {label} ")[1].splitlines()[0].split()
            assert len(row)==3 and min(map(float,row))>0
    print("PASS AC-1 and AC-2 exact receipts, rollout, recovery cuts and growth")


def business():
    sp.run([sys.executable,"-B",root/"acceptance/v17/semantics/check.py",folder/"semantics.log"],check=True)
    assert log("semantics").count("PASS frozen late plan ")==24
    coupled = log("coupled")
    assert coupled.count("PASS pending finish, retired")==24
    assert coupled.count("PASS coupled ")==24
    for tick,lanes in ((8,2),(9,4),(10,8)):
        for mode in ("normal","refuse","release","both"):
            for pressure in ("handle","process"):
                cost = 110300 if mode in ("normal","refuse") else 0
                writes = int(mode in ("normal","release"))
                outcome = "LostAuthority" if tick==10 else "RecordedOutcome"
                count = 41 if tick==8 else 42
                block = coupled.split(f"CASE {tick} {mode} {pressure}\n")[1].split("CASE ")[0]
                assert (f"PASS coupled {mode} {tick} {pressure} {lanes} FX cents {cost} bookings 2 "
                        f"order 1 AI dispatch 1 publications {writes} finish {outcome} intents {count} copied ") in block
                assert f"PASS ordered {count} business receipts" in block
    assert log("deployment").count("PASS 42 unchanged receipt rows")==4
    for lanes in (2,4,8):
        assert f"PASS pinned FX and AI {lanes} occupied lanes" in log("business")
    assert log("business").count("PASS mixed restart 40043|4|2|40041|1")==2
    assert "PASS all business controls" in log("business")
    assert log("pg").count("Test suite postgresql-conformance: PASS")==3
    print("PASS AC-4 coupled effects, proofs, tie, deployment and large restart")


def unpacked():
    for name in ("regression","external-driver","sqlite-conformance"):
        assert f"Test suite {name}: PASS" in log("unpacked")
    for lanes in (2,4,8):
        assert f"PASS unpacked PostgreSQL {lanes} lanes" in log("unpacked-pg")
    assert "one charge of 110300 cents. AI Done, one publication, no resend. Recovered 41 intents." in log("roundtrip")
    print("PASS AC-5 extracted distributions and worker")


if __name__=="__main__":
    if len(sys.argv)==1:
        manifest()
    recovery()
    cache()
    business()
    unpacked()
