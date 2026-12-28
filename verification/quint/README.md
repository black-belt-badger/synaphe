# Approval, recovery and delivery

One editor can approve or deny publication of draft 7, revision 1. Alice and
Bob relay the same durable work. If Alice crashes after the receiver publishes
but before the sender records her reply, Bob can send the request again.
What prevents a second publication?

Run [Outbox](Outbox.qnt) with the same schedule and change only the receiver.
The [plain trace](fixtures/Plain.tsv) ends with two sends and two writes.
The [keyed trace](fixtures/Keyed.tsv) ends with two sends and one write.
The receiver must commit the effect and remember the stable business key in
one transaction. It keeps that receipt for every retry and delayed delivery.

## Reproduce from a clean checkout

Use Bash, Node.js 24 (tested with 24.22.3), npm, jq 1.7, JDK 21 and the
repository's Stack 3.11.1 / GHC 9.10.3 toolchain. The lockfile pins Quint
0.35.1. Quint uses Apalache 0.62.4 to translate the models and the TLC
checker bundled with that distribution. The first run downloads dependencies.
Run from the repository root.

```bash
stack test
cd verification/quint
npm ci --ignore-scripts
npm test
npm run verify -- comparison
npm run verify
```

- `stack test` replays the seven committed traces with an independent Haskell
  transition function. It runs offline once the Haskell dependencies are installed.
- `npm test` typechecks six modules, runs 76 named Quint tests and compares
  fresh traces to the committed fixtures. CI runs both test suites.
- `npm run verify -- comparison` checks the three delivery claims below.
  `npm run verify` runs all 45 TLC checks, including negative controls.
  Allow several minutes. Use a free local port (default 8822, override with
  `QUINT_PORT`) and a writable tool cache (default `.quint`, override with
  `QUINT_HOME`).

[verify.sh](verify.sh) lists every model, schedule, property and expected
outcome. Each check requires a complete search or its expected violation.
A tool failure fails the run. Inspect `results/summary.tsv` and the matching
logs for full runs, or `results/comparison/` for the short run. The last
column counts distinct reachable states for a successful check, transitions
for a safety counterexample, or reports a cycle for a liveness violation.
TLC can choose different witnesses.

| Schedule and property | Expected result | Interpretation |
| --- | --- | --- |
| `Outbox plain atMostOneWrite` | Violated | Approve, commit, claim, send, deliver, lose the reply, claim, send, deliver. Two writes in nine transitions. |
| `Outbox step keyedSafe` | Holds over 258 reachable states | Approval precedes commit, at most one relay holds the row, and a single write corresponds to a retained receipt. |
| `Outbox step atMostOneSend` | Violated | Crash after sending and allow takeover. Both requests can be in flight. |

## Assumptions and finite bounds

The six models isolate different failure windows. Outbox follows the whole
approval-to-delivery path. The other models examine individual decisions in
more detail. Each row describes a separate finite state space. TLC explores
reachable states to exhaustion for the passing checks.

| Model | Bounds and assumptions | Named checks and controls |
| --- | --- | --- |
| [Inbox](Inbox.qnt) | Seven authenticated envelopes, one binding per tenant/source/id. A successful admission survives a crash. | `step safe` and `inboxRetryTest` distinguish pending and processed retries. `early noLoss` loses a premature acknowledgement. `unbound classified` accepts a conflicting binding. |
| [Deadline](Deadline.qnt) | One open slot, one approval and one denial, ticks 4, 5, 6, 9. Durable admission time and sequence order inputs. The timer wins at 5. A start grant lasts five ticks. | `step safe` checks ordering and start time. `deadlineRetryTest` retains the first timestamp. `restamp ordered` and `stale ordered` exhibit a lost approval. |
| [Snapshots](Snapshots.qnt) | Two workers read independently and may each win once. Revisions range from 0 to 2. Compare revision and readiness atomically. | `step oneWinner` and `step onePerRevision` hold. `readyOnly oneWinner` admits a stale claimant. `revisionOnly oneWinner` lets a fresh reader reclaim completed work. |
| [Recovery](Recovery.qnt) | One admitted fill, up to two commit requests in flight, revisions 0–2. Consumption, intent, checkpoint and original receipt share one transaction. | `recoveryBeforeTest` and `recoveryAfterTest` crash on either side of local commit. `step safe` holds. `split atomicCommit`, `consumeFirst atomicCommit` and `blind once` fail. |
| [Handoff](Handoff.qnt) | Two workers with one attempt each. A timeout leaves the old attempt live. The receiver can commit before the reply is lost. | `blind atMostOnce` and `perAttempt atMostOnce` fail. `step stableSafe` holds for a shared intent key. `once silenceMeansNoWrite` fails. |
| [Outbox](Outbox.qnt) | One immutable decision, one checkpoint and outbox row, two relays, one in-flight request per relay. Counters saturate at two. Crashes release claims and preserve messages in flight. | `outboxDeniedCommitTest`, `outboxRetryTest`, `outboxExclusiveTest` and `step keyedSafe` cover refusal, repeated resumes and contention. `premature authorised` and `broken atomicOutbox` fail when approval or atomicity is bypassed. |

Safety allows arbitrary scheduling, loss, stuttering and crashes. Progress
requires both eventual stability (faults stop) and weak fairness of the
aggregate work action (continuously enabled work eventually runs).
`Outbox step afterRecovery` starts with pending work. `Recovery step recovered`
asks whether the client eventually knows the result. In both models
`fairAlone` and `stabilityAlone` admit infinite counterexamples. Neither
progress check promises an editor will approve or a particular worker will win.

## Trace contract

[check.sh](check.sh) exports named Quint runs as ITF and projects their states
to tab-separated text. Each file starts with the initial state, followed by one
row per action. Repeated resumes can leave adjacent rows identical. The fields
are the durable decision, outbox status, both relay stages, sorted workers with
a request in flight, send and write counts, and the stored key. A dash means
an empty set. These schedules use at most two sends, so counts are exact.

[RecoverySpec.hs](../../test/RecoverySpec.hs) replays the event schedules,
checks action preconditions and compares every projected state and final
write count. The cases cover denial, duplicate and conflicting resumes,
crash before sending, crash after publication and late delivery after
completion under both receiver policies. To refresh after a deliberate
model change, run `bash check.sh --export` here, inspect the fixture diff
and run both test suites again.

These are finite models and a test interpreter. The separate
[v0.8.18 experiments](../../research/synaphe-v0.8.18/V018.md) exercise actual
local stores and deterministic receivers. A provider must establish its own
atomic receipt and retention guarantees before relying on the keyed result.
