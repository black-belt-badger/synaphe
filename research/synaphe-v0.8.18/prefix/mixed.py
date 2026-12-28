from series import db,build,sp,tempfile,Path
for policy in ["exercise","hints"]:
  with db.cluster() as restart,tempfile.TemporaryDirectory(dir=build) as temp:
    db.create("shadow")
    db.install("mixed",[10000,10000],4)
    for mode in (policy,"restart"):
        restart()
        sp.run([build/"Mixed",mode,Path(temp)/"point","+RTS","-T","-N2","-M3800m"],check=True,timeout=900)
        shape=db.sql("""SELECT count(*),count(DISTINCT lane),count(*) FILTER(WHERE rid IS NULL),
            (SELECT sum(step) FROM synaphe08.run),(SELECT depth FROM synaphe08.lineage) FROM synaphe08.receipt""")
        assert shape=="40043|4|2|40041|1",shape
        print("PASS mixed",mode,shape,flush=True)
