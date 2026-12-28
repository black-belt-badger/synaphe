"""Disposable PostgreSQL, PGDATA in private temporary storage. No inherited connection."""
import os,subprocess as sp,sys,tempfile,time,itertools
from contextlib import contextmanager
from pathlib import Path
here=Path(__file__).resolve().parent
os.chdir(here)
build=here/".build"
src=here.parent
seeds=build
envflags=["psql","-XAtq","-v","ON_ERROR_STOP=1"]
def sql(stmt):
    return sp.check_output([*envflags,"-c",stmt],text=True).strip()

def invoke(name,*args):
    sp.run([build/name,*map(str,args),"+RTS","-T","-N2","-M5200m"],check=True,timeout=1500)

@contextmanager
def cluster():
    for k in list(os.environ):
        if k.startswith("PG"): del os.environ[k]
    with tempfile.TemporaryDirectory(prefix="syn-multi-",dir="/tmp") as sock, tempfile.TemporaryDirectory(prefix="pg-") as temp:
        data=Path(temp)/"data"
        ctl=["pg_ctl","-D",data,"-w"]
        sp.run(["initdb","-D",data,"--no-locale","--encoding=UTF8","--auth-local=trust","--auth-host=reject"],stdout=sp.DEVNULL,check=True)
        def control(*args):
            sp.run([*ctl,*args],check=True,stdout=sp.DEVNULL)
        def start():
            control("-l",str(Path(temp)/"log"),"-o",f"-k {sock} -c listen_addresses='' -c unix_socket_permissions=0700 -c fsync=on -c synchronous_commit=on","start")
        def restart():
            control("-m","immediate","stop")
            start()
        start()
        os.environ.update(PGHOST=sock,PGDATABASE="postgres",PGCONNECT_TIMEOUT="5",synaphe_postgresql_datadir=str(src/"postgresql"))
        try:
            print(sql("select version()"),flush=True)
            print("SETTINGS",sql("SELECT current_setting('fsync'),current_setting('synchronous_commit'),current_setting('shared_buffers'),current_setting('max_wal_size')"),flush=True)
            yield restart
        finally:
            control("-m","fast","stop")

def create(name):
    sp.run(["createdb","--maintenance-db=postgres",name],check=True)
    os.environ["PGDATABASE"]=name

def stage(ns):
    create("source")
    t=time.monotonic()
    invoke("MultiFixture","stage",*ns)
    for j,n in enumerate(ns,1):
        for table,order in [("initial","r"),("seed","h")]:
            path=seeds/f"{table}-{j}"
            with path.open("wb") as out:
                sp.run([*envflags,"-c",f"COPY (SELECT * FROM public.{table} WHERE r={j} ORDER BY {order}) TO STDOUT"],check=True,stdout=out)
            with path.open("rb") as f: assert sum(1 for _ in f)==(1 if table=="initial" else 2*n+1)
        print("SEED",j,n,flush=True)
    print("STAGED",round(time.monotonic()-t,3),flush=True)

def install(name,ns,width=1):
    create(name)
    invoke("MultiFixture","init",width)
    sql("""CREATE UNLOGGED TABLE public.seed(r integer,h bigint,op bytea,body bytea,msg bytea);
           CREATE UNLOGGED TABLE public.initial(r integer,k bytea,b bytea,reason bytea)""")
    for table in ["initial","seed"]:
        with sp.Popen([*envflags,"-c",f"COPY public.{table} FROM STDIN"],stdin=sp.PIPE) as p:
            for j,n in enumerate(ns,1):
                with (seeds/f"{table}-{j}").open("rb") as f:
                    p.stdin.writelines(itertools.islice(f,1 if table=="initial" else 2*n+1))
            p.stdin.close()
            assert p.wait()==0
    count=sum(2*n+1 for n in ns)
    sql(f"""BEGIN;
      SET LOCAL search_path TO synaphe08,pg_catalog;
      CREATE TEMP TABLE steps ON COMMIT DROP AS
         SELECT r,max(h) AS top, (sum(max(h)) OVER(ORDER BY r)-max(h))::bigint AS prev FROM public.seed GROUP BY r;
      INSERT INTO run(aid,business,binding,step) SELECT 1,k,b,top FROM public.initial JOIN steps USING(r) ORDER BY r;
      INSERT INTO guard SELECT 1,'business',k FROM public.initial;
      INSERT INTO guard SELECT 1,'operation',op FROM public.seed;
      INSERT INTO guard SELECT 1,'message',msg FROM public.seed WHERE msg IS NOT NULL;
      INSERT INTO inbox SELECT 1,msg,r FROM public.seed WHERE msg IS NOT NULL;
      INSERT INTO receipt(aid,lane,pos,op,body,tick,height,rid,step)
        SELECT 1,1+mod(prev+h-1,{width}),1+(prev+h-1)/{width},op,body,0,prev+h,r,h FROM public.seed JOIN steps USING(r) ORDER BY r,h;
      UPDATE lane l SET pos=d.p,height=d.h FROM
       (SELECT lane,max(pos) p,max(height) h FROM receipt WHERE aid=1 GROUP BY lane) d
        WHERE l.lane=d.lane AND l.aid=1;
      INSERT INTO work SELECT 1,r,top,NULL FROM steps;
      INSERT INTO schedule SELECT 1,r,top,0,reason,false FROM public.initial JOIN steps USING(r);
      DROP TABLE public.seed,public.initial;
      SET CONSTRAINTS ALL IMMEDIATE;
      COMMIT;""")
    sql("ANALYZE")
    shape=sql("SELECT count(*),sum(octet_length(body)),sum(octet_length(body)+octet_length(op)),pg_database_size(current_database()) FROM synaphe08.receipt")
    assert int(shape.split("|")[0])==count
    assert list(map(int,sql("SELECT step FROM synaphe08.run ORDER BY rid").split()))==[2*n+1 for n in ns]
    print("SHAPE",name,",".join(map(str,ns)),shape,flush=True)

def compare():
    ns=[31,29,33]
    install("bulk",ns)
    create("ordinary")
    invoke("MultiFixture","normal",*ns)
    for table in ("guard","lane","run","owner","inbox","receipt","work","schedule","run_rid_seq"):
        def rows(db):
            os.environ["PGDATABASE"]=db
            if table=="run_rid_seq": return sql("SELECT last_value,is_called FROM synaphe08.run_rid_seq")
            return sql("SELECT t::text FROM synaphe08."+table+" AS t ORDER BY t::text")
        assert rows("ordinary")==rows("bulk"),table
    print("MATCH 3 runs, 93 turns, 8 tables and allocator",flush=True)

if __name__=="__main__":
    with cluster():
        stage([73728,32768,32768,32768,16384,16384,16384,16384])
        compare()
