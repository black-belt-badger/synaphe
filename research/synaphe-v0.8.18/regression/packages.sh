#!/usr/bin/env bash
# Build every source distribution in an independent unpacked project.
set -euo pipefail
IFS=$'\n\t'
cd "$(dirname "$0")/.."
root=$PWD
mkdir -p .build
stage=$(mktemp -d "$root/.build/packages.XXXXXXXX")
opts=()
if [[ -f .build/cabal.config ]]; then opts=(--config-file="$root/.build/cabal.config"); fi
if [[ ${1:-} == --shipped ]]; then
  cp ../synaphe*-0.8.18.0.tar.gz "$stage/"
else
  cabal "${opts[@]}" sdist all --output-directory="$stage"
fi
cd "$stage"
archives=(synaphe*-0.8.18.0.tar.gz)
[[ ${#archives[@]} == 4 ]]
for pkg in "${archives[@]}"; do tar -xzf "$pkg"; done
cat > cabal.project <<'EOF'
packages: synaphe-0.8.18.0 synaphe-sqlite-0.8.18.0 synaphe-postgresql-0.8.18.0 synaphe-driver-test-0.8.18.0
package synaphe
  optimization: False
EOF
cabal "${opts[@]}" build --offline --enable-tests all
cabal "${opts[@]}" test --offline --enable-tests test:regression test:external-driver test:sqlite-conformance \
  --test-show-details=direct | tee "$root/.build/unpacked.log"
python3 -Bu "$root/acceptance/v18/unpacked.py" "${opts[@]}" | tee "$root/.build/unpacked-pg.log"
exe=$(cabal "${opts[@]}" list-bin --offline --enable-tests exe:synaphe-demo)
"$exe" worker | tee "$root/.build/roundtrip.log"
grep -q "one charge of 110300 cents. AI Done, one publication, no resend. Recovered 41 intents." "$root/.build/roundtrip.log"
mkdir -p "$root/.build/sdist"
cp "${archives[@]}" "$root/.build/sdist/"
