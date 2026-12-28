#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
adapter=6a59c821349158fc8cab7ea7929e159c60883bc0
if [[ $# -eq 1 ]]; then
  mkdir "$work/sqlite"
  git -C "$1" archive "$adapter" | tar -x -C "$work/sqlite"
else
  git init -q "$work/sqlite"
  git -C "$work/sqlite" fetch -q --depth=1 https://github.com/black-belt-badger/synaphe-persistence.git "$adapter"
  git -C "$work/sqlite" checkout -q FETCH_HEAD
fi
cd "$work"
ln -s "$root" engine
sed '/^packages:/,$d' "$root/stack.yaml" > stack.yaml
printf '%s\n' 'packages:' '- engine' '- sqlite' >> stack.yaml
stack --system-ghc build synaphe:lib synaphe-persistence:lib
stack --system-ghc exec -- ghc -Wall -Werror -i"$here" -package synaphe \
  -package synaphe-persistence -outputdir build "$here/Main.hs" -o check
./check "$root/verification/quint/fixtures/BoundReplay.tsv" "$work/review.sqlite"
