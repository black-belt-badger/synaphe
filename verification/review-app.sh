#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
stack sdist --tar-dir "$work"
cp -R examples/review "$work/app"
cp -R verification/external-driver "$work/driver"
cp stack.yaml.lock "$work/"
sed '/^packages:/,$d' stack.yaml > "$work/stack.yaml"
tar -xzf "$work/synaphe-0.8.18.0.tar.gz" -C "$work"
printf '%s\n' 'packages:' '- app' '- driver' '- synaphe-0.8.18.0' >> "$work/stack.yaml"
cd "$work"
stack ls dependencies | grep '^synaphe '
stack run review-app
stack test synaphe-driver-test
