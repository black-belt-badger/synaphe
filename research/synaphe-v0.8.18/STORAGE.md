# Synaphe 0.6.1 · Recover a workflow from data alone

The bank has already filled an order. The budget service still has to book the cost. The fill has a receipt at revision 6, but the relay queue is empty. Elsewhere an editor approved a publication before its deadline and lost the acknowledgement. Stop the program here. What should the next worker do?

[Driver walkthrough](BACKEND.md) · [Storage operations](src/Synaphe/Storage/Types.hs) · [In-memory authority](src/Synaphe/Storage/Memory.hs) · [Pure kernel](src/Synaphe/Storage/Kernel.hs) · [Three-process example](examples/StorageDemo.hs) · [Regression tests](test/StorageSpec.hs)

## Run the experiment

From this directory use GHC 9.10.3, the bundled base, binary and bytestring packages, Bash and Python 3. No database or application service is required.

```bash
bash check.sh > run.log && python3 compare.py run.log
grep -E '^(Storage:|[123]  )' run.log
```

The check script builds the library through its clients, runs the Haskell regressions on two capabilities, invokes the demo in three separate processes and rejects thirteen invalid clients. The comparison reads the earlier Quint traces in the sibling synaphe-quint folder. Those 19 comparisons are compatibility checks. The new restart and fault-injection tests are in Haskell.

For an interactive stop between each process, use a fresh directory. The receiver fixtures and the archive contain simulated data.

```bash
cabal build --offline synaphe-demo
demo=$(cabal list-bin synaphe-demo)
dir=$(mktemp -d)
"$demo" recovery prepare "$dir"
ls -l "$dir"
"$demo" recovery resume "$dir"
ls -l "$dir"
"$demo" recovery verify "$dir"
```

| Process | What happens | Data crossing the boundary |
|---|---|---|
| prepare | The AI model returns a proposal. A guest decision is rejected. An owner decision arrives at 4. A budget reserve and bank fill follow at 5 and 6. The approval admission and fill commit both lose their replies | first.bin contains Synaphe history. budget.bin belongs to the budget receiver |
| resume | A new authority reads first.bin. The earlier approval wins even though the worker wakes at 6. Discovery finds an unclaimed booking with no outbox row. The bookshop completes at revision 9. The publisher acts once, then its relay throws before recording a response | second.bin contains a Sending job. publisher.bin contains the receiver's evidence. budget.bin reflects one booking |
| verify | Another process loads second.bin. The original Begin response is replayed without running the callback. A new lease for the exposed NoRepeat tool is refused. The authenticated fixture report then settles publication | AI Done, FX Purchased, 110300 USD cents spent. The original fill still has the revision 6 receipt |

Only bytes cross the process boundary. Reopening also requires the trusted workflow code and codecs installed in the new executable, the expected authority and its epoch. The demo obtains input identities from the same fixtures. No original registry, session, worker, lease closure or IORef survives. The independent mock receivers provide business evidence that the workflow cannot infer.

## Host API

A workflow author still imports [Synaphe](src/Synaphe.hs). A host installs one [Spec](src/Synaphe/Storage/Program.hs) per supported format. It supplies input and event decoders, canonical output encoders, business identity and resource projections. The [example registrations](examples/StoragePrograms.hs) install both the purchase and the approval workflow in one authority. The adapter has no FX or publishing branches.

```haskell
m <- newMemory authority epoch programs
let port = storage m
    cmd = StartOrLoad (identify ai A.draft)
    op = Request authority epoch (OpId "start-42") cmd
Applied (Created rid) <- submit port op
Right (Found work) <- observe port (NextWork rid)
Right page <- discover port Nothing 20
```

The example shows the successful path. Keep the operation reference before a send. Match every result in a real host. A fresh operation ID means a new storage decision. Retain the same business key for a start, the same message key for an incoming request, and the same logical effect key when the receiver contract permits repetition.

- **submit** accepts typed requests. A single authority lock serializes conflicting operations. The kernel checks the current state and the adapter installs the receipt and changes together. The same operation ID with changed bytes conflicts. Determinate negative answers are retained too. A new attempt after a Busy or Deferred result needs a fresh operation ID.
- **observe** answers Locate, Business, NextWork, NextPlan, ReadTurns, ReadObligations, ByRun, MessageStatus, TimerStatus and Outcome. Read failure, absence and a different binding have separate meanings. An operation result is historical. A business query can return a later resolution.
- **discover** returns a bounded page of run hints, a continuation and the earliest future wake when known. A scan fixes its upper run ID so continuous starts cannot prevent wraparound. Repeat scans and revalidate hints before acting. Reconcile is a prompt to inspect an obligation, with no permission to resend.
- **advanceTo** controls an absolute monotone test clock. **freeze** returns strict bytes and closes all handles to that authority. **reopen** verifies and replays the archive into fresh memory. **submitWith** supplies deterministic lost-response cuts for tests.

The [older Runtime module](src/Synaphe/Runtime.hs) remains available for the earlier exercises. Its IO-based Registry and Lease handles cannot be frozen or imported into this port. The v0.6.1 demos use Storage.Memory directly. Both paths use the same deterministic interpreter and timer identity rule.

## Atomicity and recovery

| Command | Protected decision |
|---|---|
| StartOrLoad | Validate canonical input and all ownership keys, allocate one run, install its initial decision. Duplicate starts load the original run |
| Admit | Bind the complete message including target and signal mode, honor an existing binding before fresh admission gates, assign time and sequence once |
| Publish | Recompute the winning trigger, compare revision, format and proposed decision. Save the accepted turn or terminal input rejection with its inbox or timer disposition. Preserve unrelated live relay state |
| Local | Claim or retry and install the new relay job in the same commit. External cancellation uses a keyed Cancel envelope |
| Reserve | Record one fixed sequence cut and an exclusive expiry. KeepOpen spans one tick. PauseFresh defers new keys, including replies and cancellations |
| ReserveDispatch | Also supports an eligible same-key repeat under an explicit cut. A reply for an exposed effect displaces a recovery cut. See [worker scheduling](WORKER.md) |
| Acquire | Validate eligibility and policy, advance the per-run fence, install the expiring grant |
| Begin | Recheck the exact grant, queue, clock and eligibility. Move to Sending and record first exposure with its response deadline. A permitted takeover keeps the original timer |
| Finish | Check current Sending ownership and expiry, then record the transport result. Late completions cannot overwrite a successor |

The driver returns Applied, Replayed, BindingConflict, Aborted or InDoubt. After uncertainty, query Outcome for that exact request. NotObserved cannot establish that an in-flight write will never commit. The same immutable request may be re-offered. Use MessageStatus or TimerStatus for business resolution. A rejection can change the head without changing workflow revision. A stale plan leaves the new winner intact.

The callback receives a DispatchInfo with the exact job bytes and a stable logical operation key. The callback in [dispatchOnce](src/Synaphe/Storage.hs) runs outside the transaction and only after a freshly applied, matching Begin. A historical exposure cannot grant new authority. If a callback disappears, an exposed operation may need receiver evidence, a policy-permitted takeover or human review. A receiver must enforce its own deadline and idempotency. An internal fence cannot retract external I/O.

## The timer fix

A timer now has a kind and a birth revision inside its run. The [interpreter](src/Synaphe/Deterministic.hs) computes the active calendar after every accepted transition. Unchanged kind and deadline across consecutive states retain the same birth. A removed timer that is armed again gets a fresh birth, even if its deadline is numerically identical.

| Event | Original limit | Retry limit |
|---|---|---|
| Start at revision 0 | Scheduled for 10 | Absent |
| Claim at 1 | Same activation | Absent |
| Dispatch at 2 | Superseded | Absent |
| Retry at 3 | Still superseded | Scheduled for 10, born at 3 |
| Fire at 4 | Still superseded | Fired with its own receipt |

The tests exercise the original Runtime API as well as a fresh archive reopen. The new ID prevents both a misleading recovery read and an old checkpoint firing a newer activation. Timer priority remains Limit, Response, Clock, then label and attempt. A timer wins an exact tie with mail.

## What the archive stores

The version 2 Memory archive uses one ordered operation log. Version 1 archives are rejected as Incompatible. The header includes a magic value, format version, authority, epoch and clock floor. A record stores authority, epoch, an optional run head, gate time, operation ID, full command, original result, and the initial decision or new accepted turn when applicable. It includes effects and policies, failed input resolutions, lease mutations and other operations that change no workflow revision. Speculative reads, failed transactions, handles and callbacks are excluded.

The kernel replays those records in order, compares results and turn witnesses, and reconstructs bindings, allocation, active sessions, timer dispositions, pending mail, slots, fence generations, grants, jobs and outstanding obligations. The scan is computed from restored state. This design deliberately retains the full log. A workflow journal by itself lacks the host transitions. Replaying a Begin records exposure and never invokes an adapter.

Truncated or trailing data, invalid clock progression, duplicate operation IDs, wrong authority or epoch, missing definitions and divergent witnesses fail recovery. The format uses versioned binary values and is for trusted lab archives. It has no authenticity guarantee, schema migration or compatibility promise across releases. Pin the code and codecs used to create it. Authenticated application ingress remains the host's responsibility.

## Limits of this release

- The authority is in memory. A successful command is recoverable from a subsequent complete export. An abrupt process death before export can lose all changes since the last export. The demo intentionally stops at explicit export boundaries. It does not simulate durable database commit or automatic failover.
- One active owner per archive is an operational assumption. Freezing fences the old handle only. Two independent processes can load copies of the same bytes. Do not fork a live authority or roll one back without external fencing and reconciliation.
- Scheduling is host-driven. Monotone logical time, bounded scans and dispatch opportunities do not guarantee fairness or timely receiver completion. Unanswered work requires an application decision.
- One MVar, linear indexes, full evidence retention and replay from the beginning favor inspection over throughput. There is no compaction, background worker, disk service, or database dependency.
