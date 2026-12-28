"""Per-operation logical I/O and independently observed WAL growth."""
from contextlib import closing
import json
import os
import sqlite3
import subprocess as sp
import time

from lab18 import build, control, dbrows, handoff, owner, pin, provider
from recovery import compare


def allocated(ledger):
    return [int(provider("SELECT sum(pg_total_relation_size(oid)) FROM pg_class WHERE "
                         "relnamespace='effect_owner'::regnamespace AND relkind='r'")),
            ledger.stat().st_size, ledger.stat().st_blocks * 512]


def measure(mode, count):
    with owner(enroll=False) as (_, ledger, _, restart), closing(sqlite3.connect(ledger)) as db:
        assert db.execute("PRAGMA journal_mode=WAL").fetchone() == ("wal",)
        wal = ledger.with_name(ledger.name+"-wal")
        lsn = "SELECT pg_current_wal_flush_lsn()"
        def sample(label, action):
            db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchall()
            start = provider(lsn)
            t = time.monotonic()
            result = action()
            elapsed = round(1000*(time.monotonic()-t), 3)
            size = int(provider(f"SELECT pg_wal_lsn_diff(pg_current_wal_flush_lsn(),'{start}')"))
            assert size >= 0
            print("IO", mode, label, elapsed, size, wal.stat().st_size)
            return result
        pin(sample("checkpoint", lambda:control("enroll")))
        size = 0
        # Derive logical row reads/writes from the exact keyed edits, outside
        # the timed region. The verifier below checks the final cardinality.
        payload = int(provider("SELECT sum(octet_length(rel||k||body)) FROM effect_owner.inventory18"))
        row_writes = 0
        for first in range(1,count+1,8):
            last = first+7
            def batch():
                return sp.check_output([build/"Growth",mode,str(first),str(last)], text=True,
                                       env=dict(os.environ,SYNAPHE_WITNESS_METRICS="1"),timeout=180)
            stats = sample(last, batch)
            lines = stats.splitlines()
            assert len(lines)==(17 if mode=="reserve" else 9)
            proposals = provider(f"""SELECT image FROM effect_owner.operation_receipt
               WHERE (image::jsonb->>3)::int > {(first-1)*(2 if mode=="reserve" else 1)}
               ORDER BY (image::jsonb->>3)::int""").splitlines()
            assert len(proposals) == len(lines)-1
            for index,line in enumerate(lines):
                tag, verb, local, gate, read, written = line.split()
                assert tag=="LOCK" and min(int(local),int(gate),int(read))>0
                assert (int(written)==0)==(verb=="read")
                size += int(written)
                prior = payload
                writes = 0
                if verb != "read":
                    assert len(proposals[index].encode())==int(written)
                    for rel,key,old,new in json.loads(proposals[index])[9]:
                        if old:
                            payload -= len((rel+key+old).encode())
                        if new:
                            writes += len((rel+key+new).encode())
                    payload += writes
                    row_writes += writes
                print(line,prior,payload,writes)
            assert payload == int(provider("SELECT sum(octet_length(rel||k||body)) FROM effect_owner.inventory18"))
            compare()
            if last in (32,64,128,256):
                n, total, budget = map(int,provider("""SELECT count(*),sum(octet_length(image)),
                  (SELECT octet_length(budget) FROM effect_owner.account)
                  FROM effect_owner.operation_receipt""").split("|"))
                assert total==size and n==last*(2 if mode=="reserve" else 1)
                retained = dbrows("SELECT count(*),sum(length(attempt)+length(outcome)) FROM resolutions")
                assert retained[0][0]==n
                history, = dbrows("SELECT sum(length(attempt)+length(predecessor)+length(digest)+length(outcome)) FROM history18")[0]
                print("HISTORY",mode,n,history)
                print("POINT",mode,last,n,total,budget,retained[0][1],row_writes,allocated(ledger))
        def retire():
            left = n
            while left:
                result = json.loads(control("compact",extra=("--batch","128")))
                assert result["removed"] == min(left,128)
                left -= result["removed"]
        sample("retirement",retire)
        provider("VACUUM")
        db.execute("VACUUM")
        db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchall()
        assert dbrows("SELECT count(*) FROM resolutions")==[(n,)]
        print("VACUUM", mode, allocated(ledger))
        def recover():
            restart()
            boot = handoff.boot()
            assert control("recover-seal",boot)=="SEALED"
            pin(control("activate",boot))
            assert control("readiness")=="READY"
        provider("CHECKPOINT")
        sample("restart",recover)
        compare()
        print("PASS",mode,count,"complete inventory on restart after retirement")


if __name__ == "__main__":
    measure("register",256)
    measure("reserve",128)
