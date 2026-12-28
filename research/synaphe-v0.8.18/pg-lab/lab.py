"""Run the real driver against a new non-root socket-only cluster."""
from contextlib import contextmanager
import os
from pathlib import Path
import subprocess as sp
import sys
import tempfile

root = Path(__file__).resolve().parents[1]
os.chdir(root)
cabal = ["cabal"] + (["--config-file=.build/cabal.config"] if Path(".build/cabal.config").is_file() else [])

def run(*args, **kw):
    return sp.run(args, check=True, **kw)

@contextmanager
def cluster():
    for key in list(os.environ):
        if key.startswith("PG"):
            del os.environ[key]
    with tempfile.TemporaryDirectory(prefix="synaphe08-", dir="/tmp") as tmp:
        data = str(Path(tmp)/"data")
        log = tmp+"/log"
        run("initdb","-D",data,"--no-locale","--encoding=UTF8","--auth-local=trust","--auth-host=reject",stdout=sp.DEVNULL)
        ctl = ["pg_ctl","-D",data,"-w"]
        def start():
            run(*ctl,"-l",log,"-o",f"-k {tmp} -c listen_addresses='' -c unix_socket_permissions=0700 -c fsync=on -c synchronous_commit=on","start",stdout=sp.DEVNULL)
        def restart():
            run(*ctl,"-m","immediate","stop",stdout=sp.DEVNULL)
            start()
        start()
        os.environ.update(PGHOST=tmp, PGDATABASE="postgres", PGCONNECT_TIMEOUT="5",
                          synaphe_postgresql_datadir=str(root/"postgresql"))
        try:
            print(sql("select version()"),flush=True)
            print("fsync",sql("show fsync"),"synchronous_commit",sql("show synchronous_commit"),flush=True)
            yield restart
        except BaseException:
            print("Last server events",file=sys.stderr)
            for line in Path(log).read_text().splitlines()[-12:]:
                print(line[:260],file=sys.stderr)
            raise
        finally:
            run(*ctl,"-m","fast","stop",stdout=sp.DEVNULL)

def sql(stmt):
    return sp.check_output(["psql","-XAtq","-v","ON_ERROR_STOP=1","-c",stmt],text=True).strip()

def create(name):
    run("createdb","--maintenance-db=postgres",name)
    os.environ["PGDATABASE"]=name

def laws(k):
    for i in range(1,10):
        create(f"law_{k}_{i}")
    os.environ["SYNAPHE_TEST_JOURNALS"]=str(k)
    run(*cabal,"test","--offline","--enable-tests","test:postgresql-conformance","--test-show-details=direct")

if __name__=="__main__":
    with cluster() as restart:
        for arg in sys.argv[1:]:
            if arg.isdecimal():
                laws(int(arg))
            else:
                import crash
                name,k = arg.split("-")
                width = int(k)
                os.environ["SYNAPHE_TEST_JOURNALS"]=k
                print(name,"journals =",width,flush=True)
                if name=="crash":
                    crash.matrix(create,width)
                    crash.examples(create,width,restart)
                    print("All 26 SIGKILL cases passed.",flush=True)
                elif name=="domain":
                    create(f"flow_{width}")
                    run(str(root/".build/domain"),timeout=240)
                elif name=="races":
                    crash.race("order",["Created","Owned"],create,width)
                    crash.race("tool",["Replayed","Sent"],create,width)
                else:
                    create(f"{name}_{width}")
                    run(str(crash.worker),name,timeout=240)
