"""Reopen four delayed histories under the original and two independently approved deployments."""
from pathlib import Path
import tempfile
import subprocess as sp
import os,sys

if not __debug__:
    raise RuntimeError("Enable assertions")
here=Path(__file__).resolve().parent
src=here.parents[2]
sys.dont_write_bytecode=True
sys.path.insert(0,str(src/"multi"))
import db
db.build=here/".build"
os.environ["PATH"]=str(src.parent/"v0.8-postgresql-design/.build/pg/usr/lib/postgresql/17/bin")+os.pathsep+os.environ["PATH"]

with tempfile.TemporaryDirectory(dir=db.build) as tmp:
    work=Path(tmp)
    (work/"original.cfg").write_text("business/1")
    (work/"second.cfg").write_text("business/2")
    deployments={
        "base":("main","original.cfg"),
        "new-build":("other","original.cfg"),
        "new-configuration":("main","second.cfg")
    }
    launcher=[sys.executable,src/"recovery/shadow_deployment.py"]
    def invoke(action,name,*args):
        executable,cfg=deployments[name]
        sp.run([*launcher,action,work/name,db.build/executable,work/cfg,*args],cwd=work,check=True,timeout=90)
    for name in deployments:
        invoke("pin",name)
    assert len({(work/name).read_text() for name in deployments})==3
    print("PASS three distinct approved deployments",flush=True)
    with db.cluster() as restart:
        query="SELECT lane,pos,op,body FROM synaphe08.receipt ORDER BY lane,pos"
        for mode in ("normal","refuse","release","both"):
            print("CROSS",mode,flush=True)
            name="cross"+mode
            db.create(name)
            db.create("shadow")
            os.environ["PGDATABASE"]=name
            invoke("run","base","10",mode)
            before=db.sql(query)
            assert len(before.splitlines())==42
            restart()
            assert before==db.sql(query)
            invoke("run","new-build","check","different")
            invoke("run","new-configuration","check","different")
            invoke("run","base","check","same")
            assert before==db.sql(query)
            print("PASS 42 unchanged receipt rows after restart and all three reopens",flush=True)
            db.sql("DROP DATABASE shadow")
