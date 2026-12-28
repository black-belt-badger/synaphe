#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
cd "$(dirname "$0")"
mkdir -p .build evidence
out=$PWD/.build
here=$PWD
cd ..
opts=()
if [[ -f .build/cabal.config ]]; then opts=(--config-file=.build/cabal.config); fi
cabal "${opts[@]}" build --offline --enable-tests lib:synaphe-postgresql
for source in "$@"; do
  file="$here/$source.hs"
  cabal "${opts[@]}" exec --offline --enable-tests -- ghc -v0 -XHaskell2010 -Wall -Werror -O1 -threaded \
    -rtsopts -with-rtsopts=-N2 -outputdir "$out/$source-obj" -i"$here" -irecovery -iregression -iexamples -idomain \
    -hide-all-packages -package base -package binary -package bytestring -package containers \
    -package postgresql-simple -package synaphe -package synaphe-postgresql "$file" -o "$out/$source"
done
