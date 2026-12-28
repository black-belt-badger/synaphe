"""Launch the reference worker using its independently retained deployment record."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import sqlite3

def launch(ledger, binary, args):
    with sqlite3.connect(ledger.resolve().as_uri()+"?mode=ro",uri=True) as db:
        row=db.execute("SELECT state FROM authority WHERE id=1").fetchone()
    if not row:
        raise SystemExit("HELD missing provider record")
    state=json.loads(row[0])
    if state["phase"]!="active":
        raise SystemExit("HELD provider transfer in progress")
    with binary.open("rb") as program:
        if hashlib.file_digest(program,"sha256").hexdigest()!=state["build"]:
            raise SystemExit("HELD deployment mismatch")
        env=dict(os.environ,SYNAPHE_EFFECT_LEDGER=str(ledger.resolve()),SYNAPHE_EFFECT_OWNER=state["pin"],SYNAPHE_EFFECT_DSN=state["endpoint"])
        os.execve(program.fileno(),[str(binary),*args],env)

if __name__=="__main__":
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary",type=Path,default=Path(__file__).parent/"receivers/.build/IndependentReceiver")
    parser.add_argument("ledger",type=Path)
    parser.add_argument("args",nargs="+")
    options=parser.parse_args()
    launch(options.ledger,options.binary,options.args)
