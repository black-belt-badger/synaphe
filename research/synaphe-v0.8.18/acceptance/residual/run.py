"""Measure four histories at one unchanged terminal, under private disposable PostgreSQL."""
import os
from pathlib import Path
import subprocess as sp
import sys
import tempfile

if not __debug__:
    raise RuntimeError("Enable assertions")
home = Path(__file__).resolve().parent
release = home.parents[1]
sys.path.insert(0,str(release/"multi"))
sys.dont_write_bytecode=True
import db
os.chdir(home)

def receipts(where=""):
    return db.sql(f"SELECT t::text FROM synaphe08.receipt t {where} ORDER BY lane,pos")

def experiment(turns,worker="active"):
    with tempfile.TemporaryDirectory(dir=home/".build") as test:
        db.build=db.seeds=Path(test)
        (db.build/"MultiFixture").symlink_to(release/"multi/.build/MultiFixture")
        with db.cluster() as restart:
            db.create("shadow")
            db.stage(turns)
            db.install("mixed",turns,4)
            before=receipts("WHERE rid IN (1,2)")
            def trial(mode):
                output=sp.check_output([home/".build/Probe",mode],cwd=test,text=True,timeout=180)
                assert receipts("WHERE rid IN (1,2)")==before
                shape=db.sql("""SELECT count(*),count(DISTINCT lane),count(*) FILTER(WHERE rid IS NULL),
                    (SELECT sum(step) FROM synaphe08.run),(SELECT depth FROM synaphe08.lineage) FROM synaphe08.receipt""")
                assert shape==f"{2*sum(turns)+43}|4|2|{2*sum(turns)+41}|1",shape
                return output
            observed=trial(worker)
            if worker in ("control","pressure"):
                expected=0 if worker=="control" else 32
                for milestone in ("FirstSlice","IntentsResolved"):
                    assert f"WORK {milestone} copied {expected}" in observed.splitlines()
            print(observed,end="",flush=True)
            snapshot=receipts()
            if worker!="active":
                restart()
                assert receipts()==snapshot
                print("PASS confirmed workflow receipt histories agree after immediate restart",flush=True)
                return
            first=trial("sample")
            print(first,end="",flush=True)
            assert receipts()==snapshot
            restart()
            assert receipts()==snapshot
            assert trial("sample")==first
            assert receipts()==snapshot
            print("PASS identical placements and copies after immediate PostgreSQL restart, unchanged receipt histories, same terminal, no pending work",flush=True)

if "--workers" in sys.argv:
    for mode in ("control","pressure"):
        experiment([128,128],mode)
else:
    for spec in ([128,128],[128,64],[128,32]):
        experiment(spec)
