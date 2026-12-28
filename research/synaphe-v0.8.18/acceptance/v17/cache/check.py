"""Check both cache limits, every demand switch, and steady-state replay."""
import ast
from pathlib import Path
import sys

def verify(path, long):
    caps=[1883264,1883272] if long else [1883264,1883272,1883271,1885824,1963264,2032295,2032296,2034855,2034856]
    expected={(c,l) for c in caps for l in ("handle","process")}
    results={}
    timing={}
    key=None
    for line in path.read_text().splitlines():
        w=line.split()
        if line.startswith("SECONDS_MAX_LIVE_BYTES "):
            assert float(w[3])>=0 and int(w[4])>0
            timing[int(w[2]),w[1]]=True
        elif line.startswith("CASE active "):
            key=(int(w[3]),w[2])
            assert key not in results
            results[key]={}
        elif line.startswith("PHASE "):
            reads=ast.literal_eval(w[6])
            assert len(reads)==(16 if w[2]=="mixed" or not long else 64)
            assert all(x>=0 for x in reads) and [sum(reads[:4]),sum(reads[4:]),sum(reads)]==list(map(int,w[3:6]))
            if w[1]=="0":
                assert sum(reads)==0
            if long and w[2] in ("business","counters"):
                assert sum(reads[-32:])==0,(key,w[:6])
            assert (w[1],w[2]) not in results[key]
            results[key][w[1],w[2]]=reads
        elif line.startswith("WORK IntentsResolved "):
            results[key]["worker"]=int(w[-1])
        elif line.startswith("Worker FX "):
            assert "one charge of 110300 cents. AI Done, one publication, no resend. Recovered 41 intents." in line
            results[key]["business"]=True
        elif line.startswith("PASS 555 "):
            phases=["counters","business","mixed"] if path.name=="reverse.log" else ["business","counters","mixed"]
            assert [k for k in results[key] if isinstance(k,tuple) and k[0]!="0"]==[
                (cycle,phase) for cycle in ("1","2","3") for phase in phases]
            assert len(results[key])==13 and results[key]["business"]
            results[key]["restart"]=True
    assert set(results)==set(timing)==expected
    for cap in caps:
        data=results[cap,"handle"]
        assert data==results[cap,"process"] and data["restart"]
        if cap in (1883264,1883271,1883272):
            assert data["worker"]==32
        if cap==2034856:
            assert all(not sum(v) for v in data.values() if isinstance(v,list))
    print("PASS",len(results),"long" if long else "short","cache trials with matching budget charges and restart checks")

if __name__=="__main__":
    if not __debug__: raise RuntimeError("Enable assertions")
    obs=Path(sys.argv[1])
    verify(obs/"cache.log",False)
    verify(obs/"long.log",True)
    verify(obs/"reverse.log",True)
