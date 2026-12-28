#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
cd "$(dirname "$0")/../.."
base=${SYNAPHE_BASE:-$(dirname "$PWD")}
version=$(ghc --numeric-version)
store=("${CABAL_DIR:-$HOME/.cabal}/store/ghc-$version-"*/package.db)
[[ ${#store[@]} == 1 ]]
for policy in release single cold v18; do
  out="$PWD/acceptance/v18/.build/$policy"
  mkdir -p "$out/obj"
  release="$base/synaphe-v0.8.17"
  opts=(-package synaphe-postgresql)
  if [[ "$policy" == v18 ]]; then
    release=$PWD
  elif [[ "$policy" != release ]]; then
    variant=$policy
    if [[ "$variant" == cold ]]; then variant=group; fi
    src="$base/v0.8.17-review/cache/.build/$variant"
    autogen=("$release"/dist-newstyle/build/*/"ghc-$version"/synaphe-postgresql-0.8.17.0/build/autogen)
    [[ -f "$src/Synaphe/Storage/PostgreSQL/Cache.hs" && ${#autogen[@]} == 1 ]]
    opts=(-i"$src" -i"$release/postgresql/src" -i"${autogen[0]}" -package postgresql-libpq -package cryptohash-sha256 -package random)
  fi
  ghc -v0 -XHaskell2010 -Wall -Werror -O1 -threaded -rtsopts -with-rtsopts=-N2 \
    -package-db "${store[0]}" -package-db "$release/dist-newstyle/packagedb/ghc-$version" \
    -outputdir "$out/obj" -imulti -irecovery -iregression -iexamples -idomain \
    -hide-all-packages -package base -package binary -package bytestring -package containers \
    -package postgresql-simple -package synaphe "${opts[@]}" acceptance/v18/Rotation.hs -o "$out/Rotation"
done
