"""Private PostgreSQL fixtures for delayed reply experiments."""
import os
from pathlib import Path
import subprocess as sp
import sys
import tempfile

if not __debug__:
    raise RuntimeError("Enable assertions")
lab=Path(__file__).resolve().parent
root=lab.parents[1]
src=Path(__file__).resolve().parents[3]
sys.path.insert(0,str(src/"multi"))
sys.dont_write_bytecode=True
import db

db.build=lab/".build"
os.environ["PATH"]=str(root/"v0.8-postgresql-design/.build/pg/usr/lib/postgresql/17/bin")+":/usr/lib/postgresql/17/bin:"+os.environ["PATH"]
with tempfile.TemporaryDirectory(dir=db.build) as tmp:
    work=Path(tmp)
    record=work/"deployment"
    configuration=work/"config"
    configuration.write_text("business/1")
    launcher=[sys.executable,src/"recovery/shadow_deployment.py"]
    arguments=[record,db.build/"Probe",configuration]
    sp.run([*launcher,"pin",*arguments],check=True)
    configuration.write_text("business/2")
    changed=sp.run([*launcher,"run",*arguments],capture_output=True,text=True)
    assert changed.returncode and "Deployment differs" in changed.stderr
    configuration.write_text("business/1")
    print("PASS changed codec configuration refused",flush=True)
    for path in (src/"acceptance/branches/golden").iterdir():
        (work/path.name).write_bytes(path.read_bytes())
    for path in (lab.parent/"golden").iterdir():
        (work/path.name).write_bytes(path.read_bytes())
    with db.cluster() as restart:
        for tick in sys.argv[1:] or ["8","9","10"]:
            for mode in ("normal","refuse","release","both"):
                print("CASE",tick,mode,flush=True)
                name="case"+tick+mode
                db.create(name)
                db.create("shadow")
                os.environ["PGDATABASE"]=name
                sp.run([*launcher,"run",*arguments,tick,mode],cwd=work,check=True,timeout=90)
                query="SELECT lane,pos,op,body FROM synaphe08.receipt ORDER BY lane,pos"
                before=db.sql(query)
                assert len(before.splitlines())==(41 if tick=="8" else 42)
                restart()
                assert before==db.sql(query)
                print("PASS identical ordered receipt rows through immediate PostgreSQL restart",flush=True)
                db.sql("DROP DATABASE shadow")
