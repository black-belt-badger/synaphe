"""Exercise the release controller with real independently running PostgreSQL processes."""
from contextlib import contextmanager, ExitStack
from pathlib import Path
import os
import signal
import shutil
import subprocess as sp
import sys
import tempfile
import time

from independent import rx, call, packet, receipts, query, execute, decisions, rows
sys.path.insert(0,str(rx.release/"recovery"))
import handoff

@contextmanager
def standby(dsn,stream):
    with tempfile.TemporaryDirectory(dir="/tmp",prefix="syn14-") as sock:
        data=Path(sock)/"data"
        ctl=["pg_ctl","-D",str(data),"-w"]
        execute("pg_basebackup","-d",dsn,"-D",str(data),"-c","fast","-X","fetch","-R")
        if not stream:
            with (data/"postgresql.auto.conf").open("a") as out:
                out.write("\nprimary_conninfo = ''\n")
        execute(*ctl,"-l",sock+"/log","-o",f"-k {sock} -c listen_addresses='' -c unix_socket_permissions=0700",
                "start",stdout=sp.DEVNULL)
        try:
            yield f"host={sock} dbname=provider",ctl
        finally:
            execute(*ctl,"-m","fast","stop",stdout=sp.DEVNULL)

def interrupted(directory,action,phase,pin,target=""):
    # A separate controller process dies immediately after a real SQLite commit.
    p=sp.run([sys.executable,"-c",CRASH,rx.release/"recovery",directory/"authority.sqlite",
              action,phase,pin,target,rx.binary],capture_output=True,text=True)
    assert p.returncode==91,(phase,p.stderr)

CRASH = """import json, os, sqlite3, sys
sys.path.insert(0,sys.argv[1])
import handoff
class Fault(sqlite3.Connection):
    def commit(self):
        super().commit()
        phase=json.loads(self.execute('SELECT state FROM authority').fetchone()[0])['phase']
        if phase==sys.argv[4]:
            os._exit(91)
with sqlite3.connect(sys.argv[2],factory=Fault) as db:
    handoff.transition(db,sys.argv[3],sys.argv[5],sys.argv[6],sys.argv[7])
"""

def exercise(directory,family,verb,mode):
    os.environ["SYNAPHE_RECEIVER_CACHE_BYTES"]="1024"
    host=directory/"host"
    host.mkdir()
    ledger=directory/"authority.sqlite"
    def control(action,target=None,ok=True):
        args=[sys.executable,rx.release/"recovery/handoff.py",ledger,action]
        if target:
            args.extend(["--target",target])
        p=sp.run(args,text=True,capture_output=True,timeout=40)
        assert (p.returncode==0)==ok,(action,p.stdout,p.stderr)
        return p.stdout.strip()
    with rx.cluster() as restart:
        rx.create("provider")
        source="host="+os.environ["PGHOST"]+" dbname=provider"
        os.environ["SYNAPHE_EFFECT_DSN"]=source
        pin=call(host,"install-owner")
        os.environ["SYNAPHE_EFFECT_OWNER"]=pin
        assert control("init")==pin
        with rx.cluster() as workflowRestart, ExitStack() as stack:
            rx.create("workflow")
            rx.kill(host,["die",family,"before"],"before")
            body=packet(host,family)
            oldReceipts=receipts()
            if mode=="switch":
                execute("pg_dump","-Fc","-f",str(directory/"workflow.dump"),"workflow")
                shutil.copytree(host,directory/"saved-host")
            sends=rows(host,"host","SELECT * FROM outbound ORDER BY rowid")
            if mode=="switch":
                candidate,ctl=stack.enter_context(standby(source,True))
                stale,oldCtl=stack.enter_context(standby(source,False))
                query(source,"ALTER SYSTEM SET synchronous_standby_names='*'")
                query(source,"SELECT pg_reload_conf()")
                end=time.monotonic()+15
                while query(source,"SELECT count(*) FROM pg_stat_replication WHERE sync_state='sync' AND state='streaming'")!="1":
                    if time.monotonic()>end: raise TimeoutError("standby")
                    time.sleep(.025)
            p=sp.run([rx.binary,"receiver",verb,"after"],cwd=host,input=str(list(body)),
                     text=True,capture_output=True,timeout=20)
            assert p.returncode==-signal.SIGKILL and not p.stdout
            final=call(host,"lookup-owner",packet=body)
            original=decisions(source)
            assert final!="PENDING" and oldReceipts==receipts()
            if family=="fx":
                interrupted(directory,"seal","closing",pin)
            assert control("seal")==control("seal")=="SEALED"
            launcher=[sys.executable,rx.release/"recovery/authorized_worker.py"]
            held=sp.run(launcher+[ledger,"reconcile"],cwd=host,capture_output=True,text=True)
            assert held.returncode!=0 and "transfer in progress" in held.stderr
            late="finish" if family=="fx" else "delayed"
            assert "not current" in call(host,"receiver",late,"ok",packet=body,expected=False)
            if mode=="switch":
                execute(*oldCtl,"promote",stdout=sp.DEVNULL)
                os.environ["SYNAPHE_EFFECT_DSN"]=stale
                control("activate",handoff.boot(),False)
                marker=query(source,"SELECT pg_current_wal_flush_lsn()")
                end=time.monotonic()+15
                while query(candidate,f"SELECT pg_last_wal_replay_lsn()>='{marker}'::pg_lsn")!="t":
                    if time.monotonic()>end: raise TimeoutError("replay")
                    time.sleep(.025)
                # Disable additional synchronous waits on the old, already sealed writer.
                query(source,"ALTER SYSTEM RESET synchronous_standby_names")
                query(source,"SELECT pg_reload_conf()")
                execute(*ctl,"promote",stdout=sp.DEVNULL)
            else:
                restart()
                candidate=source
            os.environ["SYNAPHE_EFFECT_DSN"]=candidate
            target=handoff.boot()
            assert "CustodyUnavailable" in call(host,"recover",family,"after","ok","inquiry")
            if family=="fx":
                interrupted(directory,"activate","assigned",pin,target)
                interrupted(directory,"activate","active",pin,target)
            grant=control("activate",target)
            assert control("activate",target)==grant and grant!=pin
            assert "not current" in call(host,"receiver",late,"ok",packet=body,expected=False)
            if mode=="switch":
                os.environ["SYNAPHE_EFFECT_DSN"]=source
                assert "not current" in call(host,"receiver",late,"ok",packet=body,expected=False)
                os.environ["SYNAPHE_EFFECT_DSN"]=candidate
            os.environ["SYNAPHE_EFFECT_OWNER"]=grant
            check=sp.run(launcher+[ledger,"lookup-owner"],input=str(list(body)),cwd=host,capture_output=True,text=True)
            assert check.returncode==0 and check.stdout.strip()==final,(check.stdout,check.stderr)
            denied=sp.run(launcher+["--binary",sys.executable,ledger,"reconcile"],cwd=host,capture_output=True,text=True)
            assert denied.returncode!=0 and "deployment mismatch" in denied.stderr
            if mode=="switch":
                workflowRestart=stack.enter_context(rx.cluster())
                rx.create("workflow")
                execute("pg_restore","--exit-on-error","-d","workflow",str(directory/"workflow.dump"))
                host=directory/"saved-host"
                assert receipts()==oldReceipts
            assert call(host,"lookup-owner",packet=body)==final
            if family=="ai":
                assert call(host,"receiver",late,"ok",packet=body)==final
            expected={"finish":"Purchased","settle":"ExecutionExcluded","tool":"Done"}[verb]
            assert call(host,"recover",family,"after","ok","inquiry").endswith(expected)
            workflowRestart()
            print(call(host,"verify",family,"after" if verb=="tool" else "before"))
            assert decisions(candidate)==original and sends==rows(host,"host","SELECT * FROM outbound ORDER BY rowid")
            print("PASS controlled",mode,family,expected,"original answer, fenced predecessor, no resend")

def registration(host):
    with rx.cluster():
        rx.create("provider")
        dsn="host="+os.environ["PGHOST"]+" dbname=provider"
        os.environ["SYNAPHE_EFFECT_DSN"]=dsn
        os.environ["SYNAPHE_EFFECT_OWNER"]=call(host,"install-owner")
        query(dsn,"ALTER TABLE effect_owner.exposure ADD CONSTRAINT registration_closed CHECK(false)")
        with rx.cluster():
            rx.create("workflow")
            assert call(host,"die","ai","before").endswith("HELD RegistrationUnavailable")
            body=packet(host,"ai")
            query(dsn,"ALTER TABLE effect_owner.exposure DROP CONSTRAINT registration_closed")
            before=receipts()
            assert call(host,"recover","ai","after","ok","inquiry").endswith("RegistrationMissing")
            assert call(host,"repair","ai").startswith("REPAIRED")
            assert call(host,"lookup-owner",packet=body)=="PENDING" and receipts()==before
            assert call(host,"recover","ai","after","ok","plain").endswith("ExecutionExcluded")
            assert len(rows(host,"host","SELECT packet FROM outbound WHERE label='tool'"))==1
            print("PASS interrupted registration held, repaired exact packet and confirmed refusal")

if __name__=="__main__":
    with tempfile.TemporaryDirectory() as work:
        registration(Path(work))
    for mode in ("restart","switch"):
        for family,verb in (("fx","finish"),("ai","tool"),("ai","settle")):
            with tempfile.TemporaryDirectory() as work:
                exercise(Path(work),family,verb,mode)
