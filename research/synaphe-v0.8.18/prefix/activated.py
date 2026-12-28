"""Activation evidence, grant fencing and mixed restore. No external callbacks."""
from series import db,build,sp,tempfile,os,Path

def invoke(*args):
    sp.run([build/"Activated",*map(str,args),"+RTS","-T","-N2"],cwd=tmp,check=True,timeout=120)
def dump(*args):
    return sp.check_output(["pg_dump","-Fp",*args],stderr=sp.PIPE,timeout=60)
def load(section):
    sp.run(["psql","-Xq","-v","ON_ERROR_STOP=1"],input=section,stdout=sp.DEVNULL,check=True,timeout=60)
with db.cluster() as restart,tempfile.TemporaryDirectory(dir=build) as tmp:
    db.create("shadow")
    db.create("original")
    invoke("seed")
    sp.run(["createdb","--maintenance-db=postgres","-T","original","rotated"],check=True)
    os.environ["PGDATABASE"]="rotated"
    invoke("rotate")
    names=["synaphe08.authority","synaphe08.activation","synaphe08.lineage"]
    admin=dump("--data-only",*["--table="+name for name in names])
    os.environ["PGDATABASE"]="original"
    invoke("prior")
    work=dump("--data-only",*["--exclude-table-data="+name for name in names])
    sections=[dump("--section=pre-data"),admin,work,dump("--section=post-data")]
    db.create("mixed")
    for section in sections:load(section)
    assert db.sql("SELECT count(*) FROM synaphe08.receipt")=="4"
    assert db.sql("SELECT depth FROM synaphe08.lineage")=="1"
    restart()
    invoke("reject","mixed")
    os.environ["PGDATABASE"]="original"
    invoke("reject","old")
    print("PASS grant interval and externally required target after restart")
for n in [2,4,8]:
    with db.cluster() as restart,tempfile.TemporaryDirectory(dir=build) as tmp:
        db.create("shadow")
        db.create("business")
        invoke("business",n)
        before=db.sql("SELECT t::text FROM synaphe08.receipt t ORDER BY lane,pos")
        assert len(before.splitlines())==41
        assert int(db.sql("SELECT count(DISTINCT lane) FROM synaphe08.receipt"))==n
        assert db.sql("SELECT depth FROM synaphe08.lineage")=="1"
        restart()
        assert db.sql("SELECT t::text FROM synaphe08.receipt t ORDER BY lane,pos")==before
        print("PASS pinned FX and AI",n,"occupied lanes, one activation, unchanged after restart")
