"""Replace the workflow installation while the independent effect owner survives."""
import os
import signal
import shutil
import subprocess as sp
import tempfile
from pathlib import Path
from support import rx, rows, packet, call, receipts

if not __debug__: raise RuntimeError("Enable assertions")
rx.binary = rx.here/".build/IndependentReceiver"

def execute(*args, **kwargs):
    return sp.run(args, check=True, timeout=90, **kwargs)

def query(dsn, sql):
    return sp.check_output(["psql", "-XAtq", "-v", "ON_ERROR_STOP=1", "-d", dsn, "-c", sql], text=True, timeout=20).strip()

def decisions(dsn):
    return query(dsn,"SELECT business,kind,publications,encode(answer,'hex') FROM effect_owner.decision ORDER BY business")

def trial(root, family, decision, mode="handover", expired=False):
    host=root/"host"
    backup=root/"external-backup"
    restored=root/"replacement"
    host.mkdir()
    with rx.cluster():
        rx.create("provider")
        endpoint="host="+os.environ["PGHOST"]+" dbname=provider connect_timeout=3"
        os.environ["SYNAPHE_EFFECT_DSN"]=endpoint
        os.environ["SYNAPHE_EFFECT_OWNER"]=call(host,"install-owner")
        with rx.cluster():
            rx.create("workflow")
            rx.kill(host,["die",family,"before"],"before")
            body=packet(host,family)
            original=receipts()
            # Recover hot local journals before taking the quiescent backup.
            for db in host.glob("*.sqlite"):
                assert rows(host,db.stem,"PRAGMA integrity_check")==[("ok",)]
            shutil.copytree(host,backup)
            execute("pg_dump","-Fc","-f",str(root/"workflow.dump"),"workflow")
            # This copy has the same provider system identifier and database OID.
            image=root/"older"
            execute("pg_basebackup","-d",endpoint,"-D",str(image),"-c","fast","-X","fetch")
            assert call(host,"lookup-owner",packet=body)=="PENDING"
            if expired:
                query(endpoint,"UPDATE effect_owner.account SET clock=9 WHERE id=1")
            interrupted=sp.run([rx.binary,"receiver",decision,"after"],cwd=host,
                               input=str(list(body)),capture_output=True,text=True,timeout=30)
            assert interrupted.returncode==-signal.SIGKILL and not interrupted.stdout
            final=call(host,"lookup-owner",packet=body)
            assert final!="PENDING"
            kind="refusal" if decision=="settle" or expired else family
            print(call(backup,"witness",kind))
            observed=decisions(endpoint)
            assert receipts()==original
        # The source workflow cluster has now been stopped and removed.
        shutil.rmtree(host)
        shutil.copytree(backup,restored)
        with rx.cluster() as restart:
            rx.create("workflow")
            execute("pg_restore","--exit-on-error","-d","workflow",str(root/"workflow.dump"))
            assert receipts()==original
            delayed="finish" if family=="fx" else "delayed"
            with tempfile.TemporaryDirectory(prefix="syn-owner-") as sock:
                execute("pg_ctl","-D",str(image),"-l",str(root/"clone.log"),"-o",
                        f"-k {sock} -c listen_addresses=''","-w","start",stdout=sp.DEVNULL)
                try:
                    stale=f"host={sock} dbname=provider"
                    older=decisions(stale)
                    assert older!=observed
                    os.environ["SYNAPHE_EFFECT_DSN"]=stale
                    assert "effect owner is not current" in call(restored,"receiver",delayed,"ok",packet=body,expected=False)
                    assert call(restored,"recover",family,"after","ok","plain")=="HELD "+family+" CustodyUnavailable"
                    assert older==decisions(stale)
                    os.environ["SYNAPHE_EFFECT_DSN"]="host="+os.environ["PGHOST"]+" dbname=workflow"
                    assert "effect owner is not current" in call(restored,"receiver",delayed,"ok",packet=body,expected=False)
                    assert receipts()==original
                finally:
                    os.environ["SYNAPHE_EFFECT_DSN"]=endpoint
                    execute("pg_ctl","-D",str(image),"-w","stop",stdout=sp.DEVNULL)
            os.environ["SYNAPHE_EFFECT_DSN"]="host="+str(root/"offline")+" connect_timeout=1"
            try:
                assert call(restored,"recover",family,"after","ok","plain")=="HELD "+family+" CustodyUnavailable"
                assert receipts()==original
            finally:
                os.environ["SYNAPHE_EFFECT_DSN"]=endpoint
            # Original provider observes delayed AI copies and keeps one final.
            if family=="ai":
                assert call(restored,"receiver",delayed,"ok",packet=body)==final
            if mode=="inquiry":
                os.environ["SYNAPHE_REVIEW_PAUSE"]="before-publish"
                try:
                    rx.kill(restored,["recover",family,"after","ok",mode],"before-publish")
                finally:
                    os.environ.pop("SYNAPHE_REVIEW_PAUSE")
                restart()
            result=call(restored,"recover",family,"after","ok",mode)
            expected="Purchased" if family=="fx" else ("ExecutionExcluded" if decision=="settle" or expired else "Done")
            assert result.endswith("RECOVERED "+family+" "+expected),result
            restart()
            print(call(restored,"verify",family,"before" if decision=="settle" or expired or (family=="fx" and mode=="inquiry") else "after"))
            assert decisions(endpoint)==observed
            if family=="fx":
                assert query(endpoint,"SELECT string_agg(kind,',' ORDER BY kind) FROM effect_owner.decision")=="finish,order,reserve"
            else:
                assert rows(restored,"host","SELECT count(*) FROM outbound WHERE label='tool'")==[(1,)]
            frozen=receipts()
            assert call(restored,"recover",family,"after","ok","plain").endswith(expected)
            assert receipts()==frozen and decisions(endpoint)==observed
            print("PASS independent",family,decision,expected,mode,"replacement cluster, stale and foreign providers fenced, replay stable")

if __name__=="__main__":
    for family,decision,mode,expired in [("fx","finish","handover",False),("fx","finish","inquiry",False),
                                         ("ai","tool","inquiry",False),("ai","settle","handover",False),
                                         ("ai","tool","inquiry",True)]:
        with tempfile.TemporaryDirectory(dir=rx.here/".build") as directory:
            trial(Path(directory),family,decision,mode,expired)
