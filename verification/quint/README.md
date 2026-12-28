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

## Replay against the public engine

`stack test` runs both the independent transition model and [the runtime caller](../../test/EngineRecoverySpec.hs) over the same seven schedules. Each runner compares all eight fields at the initial state and after every event with the committed TSV. The runtime caller uses the public in-memory store, signal inbox, conditional commit, worker leases and dispatch callback.

| Quint event | Runtime operation or observation |
| --- | --- |
| Approve or deny | Admit the decision under one immutable message key and drive the workflow. Read the resulting decision from the run. A repeated message returns its receipt. A conflicting payload leaves the first decision in force. |
| Commit | Claim the ready publication effect to create its outbox row. A competing proposal prepared at the same revision must reload. |
| Claim and send | Acquire a lease, then enter its dispatch callback. Capture the effect ID and publication payload in a controlled transport. |
| Crash | Drop the held lease or report an unknown transport outcome, discard the relay continuation and advance the authority clock through lease expiry. The test keeps the authoritative store and any queued packet. |
| Deliver and finish | Apply a queued packet at the receiver. Release the live callback with an acknowledgement on Finish. The engine's Delivered row represents transport completion. Business writes are counted separately at the receiver. |

The trace key names run 7, its publish effect and the immutable draft revision. Plain and keyed receivers both see the same stable identity. The plain receiver is a deliberate counterexample to the declared retry contract. CI substitutes it for the keyed receiver and requires the keyed fixture to detect the extra write. Late packets can still reach either receiver after a different relay finishes.

Run `verification/review-app.sh` for the [external driver](../external-driver/Main.hs) against a freshly unpacked root source distribution. Its independent append-only backend runs the shared storage conformance suite, including reopen, competing commits, retained receipts and lost acknowledgements. These tests cover authority restart separately from the worker crashes in the seven schedules. A host must retain exact request bytes and stable IDs, supervise workers, and reconcile uncertain external outcomes using receiver evidence or a supported stable-key retry. The [worker guide](../../research/synaphe-v0.8.18/WORKER.md) describes the contract.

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

[Bound response replay](../binding/README.md) projects the R3 occupied-ordinal counterexample into a shared schedule for an independent Haskell ledger, the storage worker and SQLite. Run `npm run verify -- binding` for its safety invariant and two failing controls.
