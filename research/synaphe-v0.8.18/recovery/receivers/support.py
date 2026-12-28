"""Use the unmodified release supervisor and its private socket-only PostgreSQL."""
import os,subprocess as sp,sqlite3,tempfile,sys
from pathlib import Path
from contextlib import contextmanager,closing
if not __debug__: raise RuntimeError("Enable assertions")
here=Path(__file__).resolve().parent
release=here.parents[1]
sys.dont_write_bytecode=True
sys.path.insert(0,str(release/"recovery/receivers"))
import run as rx
os.chdir(here)
build=here/".build"
build.mkdir(exist_ok=True)
os.environ["SYNAPHE_TEST_JOURNALS"]="8"
def rows(work,name,query,args=()):
    with closing(sqlite3.connect(work/(name+".sqlite"))) as conn:
        result=conn.execute(query,args).fetchall()
        conn.commit()
        return result
def receipts():
    return rx.sql("SELECT t::text FROM synaphe08.receipt t ORDER BY lane,pos")
def call(work,*args,packet=None,expected=True):
    p=sp.run([rx.binary,*args],cwd=work,capture_output=True,text=True,
             input=None if packet is None else str(list(packet)),timeout=60)
    if expected:
        assert p.returncode==0,(args,p.returncode,p.stdout,p.stderr)
        return p.stdout.strip()
    assert p.returncode!=0,(args,p.stdout,p.stderr)
    return p.stderr.strip()
def image(work):
    return [receipts(),rows(work,"receiver","SELECT * FROM actions ORDER BY rowid"),
            rows(work,"receiver","SELECT * FROM publisher"),rows(work,"receiver","SELECT * FROM budget"),
            rows(work,"host","SELECT * FROM outbound ORDER BY rowid"),
            rows(work,"provider","SELECT * FROM decisions ORDER BY seq")]
def held(work):
    return [s for (s,) in rows(work,"custody","SELECT reason FROM holds")]
def packet(work,family):
    label="finish" if family=="fx" else "tool"
    return rows(work,"host","SELECT packet FROM outbound WHERE label=? ORDER BY rowid",(label,))[0][0]
def refuse_late(work,family,body):
    verb="finish" if family=="fx" else "delayed"
    err=call(work,"receiver",verb,"ok",packet=body,expected=False)
    assert "receiver continuity unavailable" in err,err
def clean(work):
    rx.integrity(work)
def label(family,cut):return f"{family}/{cut}"
