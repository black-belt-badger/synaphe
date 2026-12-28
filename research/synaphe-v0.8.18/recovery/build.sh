#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
cd "$(dirname "$0")/.."
mkdir -p recovery/{.build,receivers/.build}
opts=()
if [[ -f .build/cabal.config ]]; then opts=(--config-file=.build/cabal.config); fi
cabal "${opts[@]}" build --offline --enable-tests lib:synaphe-postgresql lib:synaphe-sqlite
for name in "$@"; do
  out=recovery/.build
  source=("recovery/$name.hs")
  case "$name" in
    Growth|Coupled) out=acceptance/v18/.build; mkdir -p "$out"; source=(-DINDEPENDENT_OWNER -imulti -iacceptance/v18 "acceptance/v18/$name.hs");;
    IndependentReceiver) out=recovery/receivers/.build; source=(-DINDEPENDENT_OWNER recovery/receivers/Receiver.hs);;
    Receiver) out=recovery/receivers/.build; source=(recovery/receivers/Receiver.hs);;
  esac
  cabal "${opts[@]}" exec --offline --enable-tests -- ghc -v0 -XHaskell2010 -Wall -Werror -O1 -threaded \
    -rtsopts -with-rtsopts=-N2 -outputdir "recovery/.build/$name-obj" -irecovery -iregression \
    -ipg-lab -isqlite-lab -iexamples -idomain -hide-all-packages -package base -package binary \
    -package bytestring -package containers -package postgresql-simple -package sqlite-simple \
    -package process -package unix -package synaphe -package synaphe-postgresql -package synaphe-sqlite \
    "${source[@]}" -o "$out/$name"
done
