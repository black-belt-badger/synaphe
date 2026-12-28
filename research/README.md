# Synaphe research package for issue 8

[Qualification results](synaphe-v0.8.18/V018.md) · [Receiver procedure](synaphe-v0.8.18/HANDOFF.md) · [Live runner](synaphe-v0.8.18/acceptance/release18.sh)

This directory preserves the qualification snapshot of the engine now implemented in the root Stack package. The cumulative [ZIP](Synaphe-v0.8.18.zip) includes the four new Cabal
source distributions, evidence and all 6,807 members of the verified v0.8.17
review. The historical implementations and control probes live inside that ZIP.
No provider credentials, runtime installations or populated stores are required.

## Packaged replay

The local candidate on `issue-8-synaphe-v0.8.18` uses scaffold base
`769932eb6e5dcbbbe4b1796c89228eab567addbc`. The tested ZIP has SHA-256
`51e7bb7f8e48449088b078e485ed60d0cd14d3841b211decdb01c9b3f963b0f3`.

All five gates passed on the extracted code. The second run reproduced the
recovery, transfer, rollout and 24 coupled histories byte for byte. All 256
serial cache trials matched the saved worker counts and per-read vectors.
Timing, heap and physical I/O measurements vary between runs. The four
unpacked source distributions passed their suites and the worker replay.
The scaffold passed its separate 100-case QuickCheck run.

## Verify locally

From the repository root, run the following. The offline checks use Python
3.13 and the system checksum tools.

```bash
set -euo pipefail
IFS=$'\n\t'
cd research
sha256sum -c Synaphe-v0.8.18.zip.sha256
python3 -B synaphe-v0.8.18/acceptance/check.py
```

The live commands below use the prepared Linux research host. Put GHC 9.10.3,
Cabal 3.16.1.0, Hpack 0.39.6 and PostgreSQL 17 client programs on PATH. The
offline store must match that compiler and contain the manifest dependencies.
PostgreSQL clusters use local sockets, private temporary directories and
deterministic providers. Keep the unpacked programs on an executable volume.

```bash
set -euo pipefail
IFS=$'\n\t'
lab="$HOME/Dokumenty/ChatGPT/Black Belt Badger/Synaphe FX research 2026-12-25"
export PATH="$lab/v0.8-postgresql-design/.build/pg/usr/lib/postgresql/17/bin:/usr/lib/postgresql/17/bin:$PATH"
export CABAL_CONFIG="$lab/synaphe-v0.8.17/.build/cabal.config"
base="$lab/Synaphe-v0.8.17-review.zip"
# Start in research.
python3 -B synaphe-v0.8.18/acceptance/package.py "$base" --verify
mkdir -p .build
stage=$(mktemp -d "$PWD/.build/verify-XXXXXXXX")
unzip -q Synaphe-v0.8.18.zip -d "$stage"
cd "$stage/synaphe-v0.8.18"
unset SYNAPHE_BASE
python3 -B acceptance/check.py
bash acceptance/release18.sh
```

The live runner prints its fresh log directory. Use
`python3 -B acceptance/check.py "$logs"` there with the absolute log directory
as the argument. Its matrix distinguishes release counts from shadow comparisons.
The 64-read phases recovered all final 32 hits, with a 492-copy regression
across the trace in each demand order.

## Rebuild the deliverables

Use the same lab environment and base path as above. Start in
`research/synaphe-v0.8.18`. The baseline input must have SHA-256
`c96ada579a9ff80e4bdcf78c887e06d7ade8b115bb7302b5d40f4f9dca633b62`.
Use fresh logs for any changed candidate and update the results before
assembling it. The packer compares source members to the tree, verifies the
saved gates, appends the new files to a private copy and checks all historical
members byte for byte.

```bash
hpack
bash regression/packages.sh
python3 -B acceptance/package.py "$base"
python3 -B acceptance/package.py "$base" --verify
```

Run `stack test` and `git diff --check` separately from the repository root.
