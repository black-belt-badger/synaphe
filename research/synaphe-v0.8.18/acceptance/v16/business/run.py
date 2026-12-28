"""Run the v15 activation, deadline and large FX/AI controls omitted from release15.sh."""
import os
from pathlib import Path
import runpy
import sys
import tempfile

if not __debug__:
    raise RuntimeError("Enable assertions")
lab=Path(__file__).resolve().parent
root=lab.parents[1]
src=lab.parents[2]
sys.path.insert(0,str(src/"prefix"))
import series

os.environ["PATH"]=str(root/"v0.8-postgresql-design/.build/pg/usr/lib/postgresql/17/bin")+":/usr/lib/postgresql/17/bin:"+os.environ["PATH"]
db=series.db
with tempfile.TemporaryDirectory(dir=lab/".build") as directory:
    series.build=db.build=db.seeds=Path(directory)
    for name in ("Activated","Deadline","Mixed","MultiFixture"):
        (db.build/name).symlink_to(lab/".build"/name)
    for name in ("activated","deadline","mixed"):
        print("SUITE",name,flush=True)
        if name=="mixed":
            with db.cluster():
                db.stage([10000,10000])
        runpy.run_path(str(src/"prefix"/(name+".py")),run_name="__main__")
print("PASS all business controls")
