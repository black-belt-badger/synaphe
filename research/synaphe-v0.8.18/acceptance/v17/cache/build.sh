#!/usr/bin/env bash
# Build the independent probe against the release's prebuilt libraries.
set -euo pipefail
IFS=$'\n\t'
cd "$(dirname "$0")"
release=../../..
version=$(ghc --numeric-version)
shopt -s nullglob
store=("${CABAL_DIR:-$HOME/.cabal}/store/ghc-$version-"*/package.db)
if [[ ${#store[@]} != 1 ]]; then echo "Set CABAL_DIR to the v0.8.18 build's dependency store" >&2; exit 1; fi
mkdir -p .build/obj
ghc -v0 -XHaskell2010 -Wall -Werror -O1 -threaded -rtsopts -with-rtsopts=-N2 \
  -package-db "${store[0]}" -package-db "$release/dist-newstyle/packagedb/ghc-$version" \
  -outputdir .build/obj -i"$release/multi" -i"$release/recovery" -i"$release/regression" \
  -i"$release/examples" -i"$release/domain" -hide-all-packages -package base -package binary \
  -package bytestring -package containers -package postgresql-simple -package synaphe \
  -package synaphe-postgresql Probe.hs -o .build/Probe
