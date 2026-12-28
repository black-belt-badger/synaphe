#!/usr/bin/env bash
# Run from the extracted cumulative release or point SYNAPHE_BASE to its controls.
set -euo pipefail
IFS=$'\n\t'
cd "$(dirname "$0")/.."
export SYNAPHE_BASE=${SYNAPHE_BASE:-$(dirname "$PWD")}
export PYTHONDONTWRITEBYTECODE=1
unset PYTHONOPTIMIZE SYNAPHE_RECEIVER_CACHE_BYTES SYNAPHE_REVIEW_PAUSE SYNAPHE_WITNESS_METRICS
mkdir -p .build
if [[ -f .build/cabal.config ]]; then export CABAL_CONFIG="$PWD/.build/cabal.config"; fi
prior="$SYNAPHE_BASE/synaphe-v0.8.17"
out=$(mktemp -d "$PWD/.build/accept18-XXXXXXXX")
echo "Writing observations to $out"
for tool in ghc cabal initdb postgres pg_ctl pg_basebackup psql; do
  "$tool" --version
done
bash "$prior/recovery/build.sh" IndependentReceiver
bash "$prior/acceptance/v17/cache/build.sh"
bash "$SYNAPHE_BASE/v0.8.17-review/cache/build.sh"
bash recovery/build.sh IndependentReceiver Growth Coupled
bash multi/build.sh MultiFixture
for suite in v17/semantics v17/deployment v17/cache residual v16/business; do
  bash "acceptance/$suite/build.sh"
done
bash acceptance/v18/variants.sh
for suite in recovery transfer18 rollout measure coupled rotation cache; do
  echo "Running $suite"
  python3 -Bu "acceptance/v18/$suite.py" > "$out/$suite.log"
done
python3 -Bu acceptance/v17/cache/run.py > "$out/edge.log"
python3 -Bu acceptance/v17/semantics/run.py > "$out/semantics.log"
python3 -Bu acceptance/v17/deployment/cross.py > "$out/deployment.log"
python3 -Bu acceptance/residual/run.py > "$out/handles.log"
python3 -Bu acceptance/residual/run.py --workers > "$out/contention.log"
python3 -Bu acceptance/v16/business/run.py > "$out/business.log"
python3 -Bu pg-lab/lab.py 2 4 8 > "$out/pg.log"
bash regression/packages.sh --shipped
cp .build/{unpacked,unpacked-pg,roundtrip}.log "$out/"
python3 -B acceptance/check.py "$out"
