"""Simultaneous demand, isolated reads and handle replacement under both budgets."""
from cache import db, os, probes, root, sp, tempfile, Path

with tempfile.TemporaryDirectory() as work:
    db.build = db.seeds = Path(work)
    (db.build / "MultiFixture").symlink_to(root / "multi/.build/MultiFixture")
    with db.cluster() as restart:
        db.stage([128,53])
        for policy in probes:
            for pressure in ("handle","process"):
                db.install(policy+pressure,[128,53],4)
                cap = db.sql("SELECT sum(octet_length(body))*8 FROM synaphe08.receipt")
                print("CASE",policy,pressure,cap,flush=True)
                program = root / "acceptance/v18/.build" / policy / "Rotation"
                sp.run([program,pressure,cap],check=True,cwd=work,timeout=180)
                sql = "SELECT t::text FROM synaphe08.receipt t ORDER BY lane,pos"
                before = db.sql(sql)
                assert len(before.splitlines())==405
                restart()
                assert db.sql(sql)==before
                print("PASS 405 receipts, simultaneous reversal and rotation",flush=True)
