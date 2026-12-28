"""Measure demand after the released worker on disposable PostgreSQL."""
from pathlib import Path
import os
import subprocess as sp
import sys
import tempfile
import ast
import time

if not __debug__:
    raise RuntimeError("Enable assertions")
here = Path(__file__).resolve().parent
release = here.parents[2]
executable=here/".build/Probe"
sys.path.insert(0,str(release/"multi"))
sys.dont_write_bytecode = True
import db

pg = release.parent / "v0.8-postgresql-design/.build/pg/usr/lib/postgresql/17/bin"
os.environ["PATH"] = str(pg)+":/usr/lib/postgresql/17/bin:"+os.environ["PATH"]
os.chdir(here)
both = 1883264
full = 2034856
caps = [both,both+8,both+7,both+2560,both+80000,full-2561,full-2560,full-1,full]
reverse_order=sys.argv[1:]==["reverse"]
long = reverse_order or sys.argv[1:]==["long"]
pairs = "-32" if reverse_order else "32" if long else "8"
if long:
    caps = [both,both+8]

with tempfile.TemporaryDirectory(dir=here/".build") as directory:
    db.build = db.seeds = Path(directory)
    (db.build/"MultiFixture").symlink_to(release/"multi/.build/MultiFixture")
    with db.cluster() as restart:
        db.stage([128,128])
        for case,cap in enumerate(caps):
            for limiter in ("handle","process"):
                work = db.build / (limiter+str(case))
                work.mkdir()
                db.create("shadow")
                name = limiter+str(case)
                db.install(name,[128,128],4)
                def trial(mode,hints):
                    return sp.check_output([executable,mode,limiter,str(cap),hints,pairs],
                                           cwd=work,text=True,timeout=90)
                timing=work/"timing"
                start=time.monotonic()
                live=sp.check_output([executable,"active",limiter,str(cap),"background",
                    pairs,"+RTS","-t"+str(timing),"--machine-readable","-RTS"],
                    cwd=work,text=True,timeout=90)
                stats=dict(ast.literal_eval(timing.read_text().split("\n",1)[1]))
                print("SECONDS_MAX_LIVE_BYTES",limiter,cap,round(time.monotonic()-start,3),stats["max_live_bytes"])
                print(live,end="",flush=True)
                assert "one charge of 110300 cents. AI Done, one publication, no resend. Recovered 41 intents." in live
                shape = db.sql("""SELECT rid,count(*),8*greatest(320*count(*),sum(octet_length(body)))
                    FROM synaphe08.receipt WHERE rid IS NOT NULL GROUP BY rid ORDER BY rid""")
                assert shape == "1|257|941632\n2|257|941632\n3|17|69560\n4|22|82032",shape
                q = "SELECT t::text FROM synaphe08.receipt t ORDER BY lane,pos"
                terminal = db.sql(q)
                assert len(terminal.splitlines())==555
                def matching():
                    return trial("fresh","background")+trial("fresh","business")
                cold = matching()
                print(cold,end="",flush=True)
                assert db.sql(q)==terminal
                restart()
                assert db.sql(q)==terminal and matching()==cold and db.sql(q)==terminal
                db.sql("DROP DATABASE shadow")
                print("PASS 555 receipts and identical cold placement and reads across immediate restart",flush=True)
