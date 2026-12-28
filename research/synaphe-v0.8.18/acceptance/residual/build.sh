#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
lab=$(cd "$(dirname "$0")" && pwd)
release="$lab/../.."
cd "$release"
mkdir -p "$lab/.build/obj"
opts=()
if [[ -f .build/cabal.config ]]; then opts=(--config-file=.build/cabal.config); fi
cabal "${opts[@]}" exec --offline --enable-tests -- ghc -v0 -XHaskell2010 -Wall -Werror -O1 -threaded -rtsopts -with-rtsopts=-N2 -outputdir "$lab/.build/obj" -imulti -irecovery -iregression -iexamples -idomain -hide-all-packages -package base -package binary -package bytestring -package containers -package postgresql-simple -package synaphe -package synaphe-postgresql "$lab/Probe.hs" -o "$lab/.build/Probe"
