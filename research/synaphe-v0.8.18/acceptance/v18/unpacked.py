"""Use only the extracted project's PostgreSQL package for these laws."""
import os
from pathlib import Path
import subprocess as sp
import sys

project = Path.cwd()
sys.path.insert(0,str(Path(__file__).resolve().parents[2]/"pg-lab"))
from lab import cluster, create

with cluster():
    os.environ["synaphe_postgresql_datadir"] = str(project/"synaphe-postgresql-0.8.18.0")
    for width in (2,4,8):
        for number in range(1,10):
            create(f"law_{width}_{number}")
        os.environ["SYNAPHE_TEST_JOURNALS"] = str(width)
        sp.run(["cabal",*sys.argv[1:],"test","--offline","--enable-tests",
                "test:postgresql-conformance","--test-show-details=direct"],check=True,cwd=project)
        print("PASS unpacked PostgreSQL",width,"lanes",flush=True)
