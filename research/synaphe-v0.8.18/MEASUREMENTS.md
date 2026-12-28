# Synaphe v0.8.15 acceptance

## Provider recovery

The enrolled reference receiver ran against a separate PostgreSQL process from the workflow. FX recovered Purchased with one order, a 110,300-cent charge and budget version 2. AI recovered Done with one publication and ExecutionExcluded with zero. Each positive run repeated the provider restart after the first recovery and compared the retained decision and outbound records. The refusal cases include a controller interrupted during Closing and a committed provider seal whose controller receipt was lost. A deferred provider commit failure left the independent witness ahead. Recovery held and preserved the workflow receipts and outbound records. [Recovery observations](evidence/v15/recovery.log)

The tests use synthetic transactional effects, private PostgreSQL processes and SQLite files on one machine. They exercise process loss and WAL restart. Device loss and failover of a real external service require independent deployment testing.

## Verified cache retention

Each trial made 12 NextWork reads over two background histories and the FX and AI runs. The exact-fit budget copied zero rows for all three access orders. With one byte less, each handle-limited and process-limited case copied three rows, including after PostgreSQL restart. The tested background pairs were 257/257, 257/129 and 257/65 rows. In the 257/257 fresh alternating case, v0.8.14 copied 1,285 rows. The new handle also reports the actual admitted heads and remaining capacity. [Placement observations](evidence/v15/residual.log)

In the one-byte-short growth trials an earlier business prefix survived. The worker copied one row by confirmation, including in the older single-background workload where v0.8.14 copied zero. The first useful slice still copied zero in that workload. A handle opened while a competitor consumed all capacity started empty. Its first useful slice copied 32 rows even though a later independent preview matched four heads. Counts measure copied receipt rows and estimated retention. They do not measure throughput or maximum process memory. [Growth](evidence/v15/growth.log) · [Competing opens](evidence/v15/contention.log)

## Shadow decisions

The eight fixed plan files came from the v0.8.13 worker. The v0.8.15 tests checked the complete plans on live, cold and warm handles for fill/publish, fill/refuse, reject/publish and reject/refuse. Each case resolved 41 intents and preserved all 41 ordered receipts across an immediate restart. The reconstructed fold agreed with ordinary replay at cuts 34 through 39 and sample times 8, 9 and 10. Changing the alternative completion in the test registration exposed the first FX difference at cut 37 and the AI refusal difference at cut 39. The reference worker alone submitted commands. [Branch observations](evidence/v15/branches.log)

The tests also exercise controlled restart and standby handoff, PostgreSQL driver conformance at one and four lanes, and the core, external driver and SQLite tests built from unpacked Cabal distributions. [Controlled transfers](evidence/v15/controlled.log) · [PostgreSQL](evidence/v15/postgresql.log) · [Unpacked packages](evidence/v15/unpacked.log)
