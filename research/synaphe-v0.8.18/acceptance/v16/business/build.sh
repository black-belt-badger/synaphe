#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
lab=$(cd "$(dirname "$0")" && pwd)
build="$lab/.build"
cd "$lab/../../.."
mkdir -p "$build"
opts=()
if [[ -f .build/cabal.config ]]; then opts=(--config-file=.build/cabal.config); fi
for name in Activated Deadline Mixed MultiFixture; do
  file="prefix/$name.hs"
  extra=()
  if [[ $name == Deadline ]]; then extra=(regression/Cuts.hs -main-is Deadline); fi
  if [[ $name == MultiFixture ]]; then file=multi/MultiFixture.hs; fi
  cabal "${opts[@]}" exec --offline --enable-tests -- ghc -v0 -XHaskell2010 -Wall -Werror -O1 -threaded \
    -rtsopts -with-rtsopts=-N2 -outputdir "$build/$name-obj" -imulti -iprefix -irecovery -iregression -iexamples -idomain \
    -hide-all-packages -package base -package binary -package bytestring -package containers \
    -package postgresql-simple -package synaphe -package synaphe-postgresql "$file" "${extra[@]}" -o "$build/$name"
done
