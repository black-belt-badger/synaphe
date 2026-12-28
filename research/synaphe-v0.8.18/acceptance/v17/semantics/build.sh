#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
lab=$(cd "$(dirname "$0")" && pwd)
src="$lab/../../.."
out="$lab/.build"
mkdir -p "$out/.build/15" "$out/obj"
cp "$src/acceptance/branches/fixture.py" "$out/fixture.py"
python3 -B "$out/fixture.py" "$src" 15
python3 -B "$lab/delay.py"
shopt -s nullglob
ghc_version=$(ghc --numeric-version)
stores=("${CABAL_DIR:-$HOME/.cabal}/store/ghc-$ghc_version-"*/package.db)
if [[ ${#stores[@]} != 1 ]]; then echo "Set CABAL_DIR to the v0.8.18 build's dependency store" >&2; exit 1; fi
cd "$src"
ghc -v0 -XHaskell2010 -Wall -Werror -O1 -threaded -rtsopts -with-rtsopts=-N2 \
  -package-db "${stores[0]}" -package-db "$src/dist-newstyle/packagedb/ghc-$ghc_version" \
  -outputdir "$out/obj" -i"$out/.build/15" -imulti -irecovery -iregression -iexamples -idomain \
  -hide-all-packages -package base -package unix -package binary -package bytestring -package containers \
  -package postgresql-simple -package synaphe -package synaphe-postgresql "$lab/Probe.hs" -o "$out/Probe"
