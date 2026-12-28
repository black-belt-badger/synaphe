# Synaphe v0.8.18 research candidate

This is a local, deterministic research installation. The four Cabal packages
and the receiver lab belong to the research archive. They do not change the
separate Stack engine scaffold or assign adapters to the engine repository.

## Reproduce the results

Use the cumulative ZIP with its checksum. Extract it into an empty directory.
Keep the older release directories and the four 0.8.18.0 tarballs beside
`synaphe-v0.8.18`. The two commands below run from the new release directory.

```sh
python3 -B acceptance/check.py
bash acceptance/release18.sh
```

The first command checks the manifest and saved evidence offline. The second
builds the archived controls, the candidate and the receiver experiments, runs
the live gates and tests all four clean source distributions. It writes new
logs under `.build`. Use a non-root Linux account, GHC 9.10.3, Cabal 3.16.1.0,
the prepared offline Cabal store and config, Python 3.13 with SQLite JSON1,
libpq and PostgreSQL 17 client and server programs on PATH. Set CABAL_CONFIG
to the offline config if needed. Hpack 0.39.6 generates synaphe.cabal from
package.yaml. The experiments create private disposable clusters on local
sockets. Allow space for the 40,043-row exercise and several minutes for the
serial cache controls. No external provider is contacted.

The source distributions contain the workflow library and example, SQLite
and PostgreSQL adapters and the external driver tests. The cumulative release
also supplies the research-only receivers, test oracles, commands and evidence.
See [handoff](HANDOFF.md) for recovery boundaries and [results](V018.md)
in that release for the per-gate observations and limits.

## Admission

Verified page replay retains the largest usable prefix beside current residents.
After checking the complete run, the adapter simulates actual trimming using
its measured bytes and the current handle and process allowance. The eviction
cost is the total steps of all displaced histories. An extension competes when
the youngest victim has aged at least 24 touches and its age times the steps
copied covers twice that total. At less than one minimum row free, an absent
run may replace one victim to establish its first base. An unsuccessful read
still advances the clock. A shared-cache miss and its successful installation
together cost one touch. No additional uncharged history is kept.

The process reservation is rechecked on installation. This heuristic changes
placement only. Ordinary authenticated replay serves all reads. Reconstruction,
codec comparisons and cache previews remain shadow-only.
