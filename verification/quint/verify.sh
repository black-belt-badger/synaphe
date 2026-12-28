#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'
cd "$(dirname "$0")"
q=node_modules/.bin/quint
if [[ ! -x "$q" ]]; then echo "Run npm ci first." >&2; exit 1; fi
export QUINT_HOME="${QUINT_HOME:-$PWD/.quint}"
case "${1:-all}" in
  all) out=results ;;
  comparison) out=results/comparison ;;
  binding) out=results/binding ;;
  *) echo "Usage: npm run verify [-- comparison|binding]" >&2; exit 2 ;;
esac
mkdir -p "$out"
printf 'module\tstep\tproperty\tresult\tstates-or-transitions\n' > "$out/summary.tsv"
verify() {
  local model=$1 step=$2 prop=$3 expected=$4 log="$out/$1-$2-$3.log"
  local result count kind=${5:-invariant}
  local diagnostic='Invariant [^ ]+ is violated'
  if [[ "$kind" == temporal ]]; then diagnostic='Temporal property .* was violated'; fi
  if "$q" verify "$model.qnt" --backend=tlc --apalache-version=0.62.4 \
      --server-endpoint="localhost:${QUINT_PORT:-8822}" \
      --step="$step" "--$kind=$prop" --verbosity=3 >"$log" 2>&1; then
    result=holds
    if ! grep -q '0 states left on queue' "$log" || ! grep -q 'No error has been found' "$log"; then
      tail -30 "$log" >&2; return 1
    fi
    count=$(sed -nE 's/.*generated, ([0-9,]+) distinct states found.*/\1/p' "$log" | tail -1)
    [[ -n "$count" ]] || { tail -30 "$log" >&2; return 1; }
    printf '%-9s %-13s %-26s holds over %s reachable states\n' "$model" "$step" "$prop" "$count"
  else
    result=violated
    if ! grep -Eq "$diagnostic" "$log" || ! grep -q 'found a counterexample' "$log"; then
      tail -30 "$log" >&2; return 1
    fi
    if [[ "$kind" == temporal ]]; then
      grep -Eq 'Back to state|Stuttering|Stuttering step' "$log" || { tail -30 "$log" >&2; return 1; }
      count=cycle
      printf '%-9s %-13s %-26s counterexample with an infinite suffix\n' "$model" "$step" "$prop"
    else
      count=$(grep -c '^State [0-9]' "$log")
      count=$((count-1))
      printf '%-9s %-13s %-26s counterexample in %s transitions\n' "$model" "$step" "$prop" "$count"
    fi
  fi
  printf '%s\t%s\t%s\t%s\t%s\n' "$model" "$step" "$prop" "$result" "$count" >> "$out/summary.tsv"
  if [[ "$result" != "$expected" ]]; then
    echo "Expected $expected. Inspect $log." >&2
    return 1
  fi
}

if [[ "${1:-all}" != comparison ]]; then
  verify BoundReplay step safe holds
  verify BoundReplay ordinal safe violated
  verify BoundReplay redispatch safe violated
fi
if [[ "${1:-}" == binding ]]; then exit 0; fi

verify Outbox plain atMostOneWrite violated
verify Outbox step keyedSafe holds
verify Outbox step atMostOneSend violated
if [[ "${1:-}" == comparison ]]; then exit 0; fi

verify Outbox premature authorised violated
verify Outbox broken atomicOutbox violated
verify Outbox plain common holds
verify Outbox step doneMeansDrained violated
verify Outbox step fairAlone violated temporal
verify Outbox step stabilityAlone violated temporal
verify Outbox step afterRecovery holds temporal
verify Outbox plain plainAfterRecovery holds temporal
verify Inbox bare classified violated
verify Inbox payloadOnly classified violated
verify Inbox unbound classified violated
verify Inbox early noLoss violated
verify Inbox step safe holds
verify Deadline timersFirst ordered violated
verify Deadline inclusive ordered violated
verify Deadline biased ordered violated
verify Deadline stale ordered violated
verify Deadline restamp ordered violated
verify Deadline logical freshStart violated
verify Deadline step safe holds
verify Recovery blind once violated
verify Recovery split atomicCommit violated
verify Recovery consumeFirst atomicCommit violated
verify Recovery latest honest violated
verify Recovery step safe holds
verify Recovery step fairAlone violated temporal
verify Recovery step stabilityAlone violated temporal
verify Recovery step recovered holds temporal
verify Snapshots naive oneWinner violated
verify Snapshots readyOnly oneWinner violated
verify Snapshots revisionOnly onePerRevision holds
verify Snapshots revisionOnly oneWinner violated
verify Snapshots step oneWinner holds
verify Snapshots step onePerRevision holds
verify Handoff once noRetrySafe holds
verify Handoff once silenceMeansNoWrite violated
verify Handoff blind atMostOnce violated
verify Handoff perAttempt atMostOnce violated
verify Handoff step stableSafe holds
verify Handoff step notStranded violated
verify Handoff reconcile noRetrySafe holds
verify Handoff blind noDangerAfterConfirmation violated
