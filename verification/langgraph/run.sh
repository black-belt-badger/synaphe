#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
cd "$(dirname "$0")"

case "${1:-}" in
  ts) probe=(node probe.ts) ;;
  py) probe=(.venv/bin/python probe.py) ;;
  *) echo "Usage: bash run.sh ts|py [--export]" >&2; exit 2 ;;
esac
if [[ $# -gt 2 || ( $# -eq 2 && $2 != --export ) ]]; then
  echo "Usage: bash run.sh ts|py [--export]" >&2
  exit 2
fi
work=$(mktemp -d)
trap 'rm -r "$work"' EXIT

invoke() {
  timeout 240 "${probe[@]}" "$work/$1" "$2" > "$work/$1/$2.json"
}

record() {
  local scenario=$1 action=$2 dir="$work/$1"
  jq -ceS --arg scenario "$scenario" --rawfile entries "$dir/entries" --rawfile writes "$dir/writes" '
    .scenario = $scenario |
    .entries = ($entries | split("\n") | map(select(length > 0)) | sort) |
    .effects = ($writes | split("\n") | map(select(length > 0))) |
    .pending |= sort
  ' "$dir/$action.json" >> "$work/$scenario.jsonl"
}

observe() {
  invoke "$1" "$2"
  record "$1" "$2"
}

mkdir "$work/start"
touch "$work/start/writes"
observe start pause
observe start inspect

# Fork only after the inspection process has closed its SQLite connection.
for scenario in sequential retry crash conflict concurrent; do
  cp -R "$work/start" "$work/$scenario"
done

sequential() {
  for action in unknown approve duplicate defaultDuplicate; do
    observe sequential "$action"
  done
}

crash() {
  local status=0
  invoke crash crash || status=$?
  if [[ $status != 73 ]]; then
    echo "Expected process exit 73 after the receiver write, got $status" >&2
    return 1
  fi
  observe crash inspect
  observe crash recover
}

race() {
  local scenario=$1 other=$2 answer=$3 dir="$work/$1"
  # Bound both processes even if one fails before reaching the barrier.
  invoke "$scenario" A &
  local first=$!
  invoke "$scenario" "$other" &
  local second=$!
  # Both have returned from interrupt() on the same thread before either
  # node can return its answer. Release A first, then B, to fix the order.
  until [[ -s "$dir/A.ready" && -s "$dir/$other.ready" ]]; do
    kill -0 "$first" "$second" || return 1
    sleep 0.1
  done
  [[ $(<"$dir/A.ready") == yes && $(<"$dir/$other.ready") == "$answer" ]]
  touch "$dir/A.go"
  wait "$first"
  record "$scenario" A
  touch "$dir/$other.go"
  wait "$second"
  record "$scenario" "$other"
  observe "$scenario" inspect
}

sequential &
sequential_pid=$!
observe retry retry &
retry_pid=$!
crash &
crash_pid=$!
race conflict B no &
conflict_pid=$!
failed=0
for pid in "$sequential_pid" "$retry_pid" "$crash_pid" "$conflict_pid"; do
  wait "$pid" || failed=1
done
if [[ $failed != 0 ]]; then exit 1; fi

race concurrent B-yes yes
cat "$work"/{start,sequential,retry,crash,conflict,concurrent}.jsonl > "$work/trace.jsonl"
if [[ "${2:-}" == --export ]]; then
  cp "$work/trace.jsonl" "fixtures/$1.jsonl"
else
  diff -u "fixtures/$1.jsonl" "$work/trace.jsonl"
fi
