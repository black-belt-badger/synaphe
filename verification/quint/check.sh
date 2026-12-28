#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
cd "$(dirname "$0")"

quint=node_modules/.bin/quint
if [[ ! -x "$quint" ]]; then
  echo "Run npm ci --ignore-scripts first." >&2
  exit 1
fi

# Isolate runs so a removed or renamed test cannot leave a usable stale trace.
traces=$(mktemp -d)
trap 'rm -rf "$traces"' EXIT
for model in Inbox Deadline Snapshots Recovery Handoff Outbox BoundReplay; do
  "$quint" typecheck "$model.qnt"
  "$quint" test "$model.qnt" --backend=typescript --out-itf="$traces/{test}.json"
done

# Project each state, including unchanged states on repeated resume. Keep a
# canonical order for the two workers regardless of ITF map and set ordering.
for name in Denied Retry BeforeSend Plain Keyed LatePlain LateKeyed; do
  test_name="outbox${name}Test"
  jq -er '
    select(.["#meta"].status == "passed") |
    (["decision", "row", "Alice", "Bob", "wire", "sends", "writes", "receipt"],
     (.states[].s |
      (.relay["#map"] | map({key: .[0], value: .[1]}) | from_entries) as $relay |
      [.decision.tag, .row.tag, $relay.Alice.tag, $relay.Bob.tag,
       (.wire["#set"] | sort | join(",") | if . == "" then "-" else . end),
       .sends["#bigint"], .writes["#bigint"],
       (.receipts["#set"] | if length == 0 then "-" else join(",") end)]))
    | @tsv
  ' "$traces/$test_name.json" > "$traces/$name.tsv"
  if [[ "${1:-}" == --export ]]; then
    cp "$traces/$name.tsv" "fixtures/$name.tsv"
  else
    diff -u "fixtures/$name.tsv" "$traces/$name.tsv"
  fi
done

jq -er 'select(.["#meta"].status == "passed") |
  .states[].s | [.input,.reply,.models["#bigint"],.writes["#bigint"],.pending] | @tsv' \
  "$traces/boundScheduleTest.json" > "$traces/BoundReplay.tsv"
if [[ "${1:-}" == --export ]]; then
  cp "$traces/BoundReplay.tsv" fixtures/BoundReplay.tsv
else
  diff -u fixtures/BoundReplay.tsv "$traces/BoundReplay.tsv"
fi
