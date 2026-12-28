"""Separate full service recovery, both diagnostic folds, and optional miss."""
from pathlib import Path
import tempfile,subprocess as sp,os,sys
if not __debug__: raise RuntimeError("Enable assertions")
here=Path(__file__).resolve().parent
sys.path.insert(0,str(here.parent/"multi"))
import db
build=here/".build"
cases={"smoke":(2,[32,32],[0,1]),"medium":(4,[2048]*4,[0,1,512]),
       "limit":(8,[16383,16384],[1]),"long":(4,[512]*4,[2048])}
def invoke(*args,binary="Bench"):
    run=sp.run([build/binary,*map(str,args),"+RTS","-T","-N2","-M3800m"],stdout=sp.PIPE,text=True,timeout=1200)
    print(run.stdout,end="",flush=True)
    run.check_returncode()
    return run.stdout.splitlines()
def shape():
    return db.sql("""SELECT count(*),count(DISTINCT lane),sum(octet_length(op)+octet_length(body)),
     (SELECT sum(step) FROM synaphe08.run),(SELECT count(*) FROM synaphe08.inbox) FROM synaphe08.receipt""")
def series(name):
    width,ns,targets=cases[name]
    total=sum(2*n+1 for n in ns)
    print("SERIES",name,width,total,len(ns),flush=True)
    with tempfile.TemporaryDirectory(dir=build) as temp,db.cluster() as restart:
        d=Path(temp)
        db.create("shadow")
        db.install("authority",ns,width)
        pin=d/"pin"
        missing=d/"missing"
        missing.write_bytes(bytes(32))
        restart()
        invoke("capture",pin)
        assert len(pin.read_bytes())==32
        os.environ["PGDATABASE"]="shadow"
        size=db.sql("SELECT octet_length(payload) FROM synaphe_shadow.generation")
        assert int(size)>0
        print("BYTES",size,flush=True)
        os.environ["PGDATABASE"]="authority"
        already=0
        for perRun in targets:
            if perRun>already:invoke("grow",perRun-already,*[n+already for n in ns])
            already=perRun
            extra=2*perRun*len(ns)
            before=shape()
            count,used,volume,steps,inbox=map(int,before.split("|"))
            assert count==steps==extra+total and used==width and inbox==sum(ns)+extra//2
            print("CASE",extra,before,flush=True)
            modes=["service","hit","hit","service"]
            if name=="long":modes=["service","hit","buffer","buffer","hit","service"]
            if name=="smoke" or (name=="medium" and extra==8):modes+=["miss"]
            for i,mode in enumerate(modes):
                print("SAMPLE",i,mode,flush=True)
                if mode=="service":
                    clone=f"client{extra}_{i}"
                    sp.run(["createdb","--maintenance-db=postgres","-T","authority",clone],check=True)
                    os.environ["PGDATABASE"]=clone
                    restart()
                    lines=invoke("service",*[n+already for n in ns])
                    assert f"ADVANCED {len(ns)}" in lines
                    assert int(shape().split("|")[0])==count+2*len(ns)
                    os.environ["PGDATABASE"]="authority"
                else:
                    restart()
                    lines=invoke("check",missing if mode=="miss" else pin,binary="Buffered" if mode=="buffer" else "Bench")
                    expected="Right (PrefixMiss Incomplete)" if mode=="miss" else f"Right (PrefixAgrees {len(ns)} {total} {extra})"
                    assert expected in lines,lines
                assert shape()==before
            print("PASS CUT",extra,flush=True)
        restart()
        assert shape()==before
        print("PASS WAL",name,flush=True)
if __name__=="__main__":
    if sys.argv[1]=="stage":
        with db.cluster(): db.stage([16383,16384,2048,2048])
    else: series(sys.argv[1])
