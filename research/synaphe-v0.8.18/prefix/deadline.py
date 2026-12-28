from series import db,build,sp,tempfile
for stamp in [4,5]:
    with db.cluster() as restart,tempfile.TemporaryDirectory(dir=build) as temp:
        db.create("shadow")
        db.create("authority")
        def run(action):
            sp.run([build/"Deadline",action,str(stamp),"+RTS","-T","-N2"],cwd=temp,check=True,timeout=120)
        query="SELECT t::text FROM synaphe08.receipt t ORDER BY tick,height,lane,pos"
        run("capture")
        before=db.sql(query)
        assert len(before.splitlines())==9
        restart()
        assert db.sql(query)==before
        run("continue")
        after=db.sql(query)
        assert after.startswith(before+"\n") and len(after.splitlines())==(11 if stamp==4 else 10)
        restart()
        run("recheck")
        assert after==db.sql(query)
        print("PASS independent AI approval at",stamp,"and two WAL restarts",flush=True)
