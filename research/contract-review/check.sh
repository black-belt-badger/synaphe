#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
here=$(cd "$(dirname "$0")" && pwd)
repos=${1:?Pass the directory containing the Synaphe repository checkouts}
repos=$(cd "$repos" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

python3 "$here/review.py" "$repos/synaphe-ai"
run_probe() {
  local repo=$1 commit=$2 probe=$3
  shift 3
  local stage="$work/$repo"
  mkdir -p "$stage" "$stage/data"
  git -C "$repos/$repo" archive "$commit" | tar -x -C "$stage"
  (
    cd "$stage"
    stack --system-ghc build
    stack --system-ghc exec -- ghc -Wall -Werror "$@" -outputdir "$stage/build" "$here/$probe.hs" -o "$stage/probe"
    "$stage/probe" "$stage/data"
  )
}
run_probe synaphe-demo 477c1ed ReceiverProbe -iapp -package synaphe-ai -package sqlite-simple
run_probe synaphe-persistence 6a59c82 RestoreProbe -package synaphe -package synaphe-persistence
