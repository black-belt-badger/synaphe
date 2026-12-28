#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
lab=$(cd "$(dirname "$0")" && pwd)
src="$lab/../../.."
out="$lab/.build"
mkdir -p "$out/generated/.build/.build/15" "$out/obj"
cp "$src/acceptance/branches/fixture.py" "$out/generated/.build/fixture.py"
cp "$src/acceptance/v17/semantics/delay.py" "$out/generated/delay.py"
python3 -B "$out/generated/.build/fixture.py" "$src" 15
python3 -B "$out/generated/delay.py"
shopt -s nullglob
ghc_version=$(ghc --numeric-version)
stores=("${CABAL_DIR:-$HOME/.cabal}/store/ghc-$ghc_version-"*/package.db)
if [[ ${#stores[@]} != 1 ]]; then echo "Set CABAL_DIR to the v0.8.18 build's dependency store" >&2; exit 1; fi
cd "$src"
for entry in main other; do
  ghc -v0 -XHaskell2010 -Wall -Werror -O1 -threaded -rtsopts -with-rtsopts=-N2 \
    -package-db "${stores[0]}" -package-db "$src/dist-newstyle/packagedb/ghc-$ghc_version" \
    -outputdir "$out/obj" -i"$out/generated/.build/.build/15" -imulti -irecovery -iregression -iexamples -idomain \
    -hide-all-packages -package base -package unix -package binary -package bytestring -package containers \
    -package postgresql-simple -package synaphe -package synaphe-postgresql -main-is "Main.$entry" "$lab/Probe.hs" -o "$out/$entry"
done
