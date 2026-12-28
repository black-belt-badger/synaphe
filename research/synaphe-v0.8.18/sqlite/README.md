# synaphe-sqlite 0.8.12.0

A local SQLite adapter for the public Synaphe storage contract. One authority uses a workflow database and a small attached continuity database. The receiver has its own independent commit. The workflow author's API is unchanged. The runtime adds a ninth command for bounded dispatch opportunities.

The SQLite format is unchanged from v0.8.3.

**Upgrade from v0.8.2.** Quiesce workers and use `SQLite.migrateWork absolutePath backend clock` on the original schema 2 file pair. It audits both files and the old projection, then rebuilds and verifies the schedule, renews the continuity seal and publishes schema 3 in one transaction. Repeating the call audits the current format. Reopen and retain a new external resume point before serving. Discard old discovery cursors. Schema 1 remains unsupported. Never provision a fresh authority in response to a recovery error.

## Host API

```haskell
import Synaphe.Storage
import Synaphe.Storage.Backend (Backend(..))
import qualified Synaphe.Storage.SQLite as SQLite

let backend = Backend (Authority "shop") (Epoch 1) programs
Right handle <- SQLite.initialize "shop.sqlite" backend SQLite.Manual
let port = SQLite.storage handle
Right () <- SQLite.advanceTo handle 4
Right page <- discover port Nothing 20

-- Another worker, same original files, same definitions and time domain
Right replacement <- SQLite.reopen "shop.sqlite" backend SQLite.Manual
```

These are success patterns for a lab. Handle errors explicitly in a real host. Manual time moves only through `advanceTo`. For a live host supply `Sampled "shop/seconds-v1" trustedTime`. Every worker must agree on the time domain and units. Backward samples below the committed floor fail. Live eligibility uses a fresh sample after protection. The receiver must enforce its own cutoff.

## One submission

1. [Prepare](src/Synaphe/Storage/SQLite/Internal.hs) the immutable typed request. Check the header and historical outcome on a short read snapshot. Exact duplicates and binding conflicts finish here, even if another connection has reserved the writer. Retry after an unavailable read according to the failure information.
2. On a miss, materialize strict SQL rows for the affected run after the latest cached step. A duplicate message can point to another run. Close the read transaction and connection before verifying the prefix. A cold load uses `restoreRun`. A cache hit uses `extendRun`, including an empty suffix. A handle keeps at most 128 run entries. Memory usage still varies with history size. No live session is serialized.
3. Enter `BEGIN IMMEDIATE`, check identity and continuity again, and let `decide` recheck the operation before reading protected facts. The writer can check a prepared run head. Its reader has no path to load history. A changed head unwinds the writer before preparation repeats. After 32 refresh retries return `Aborted Contended`. A caller may offer the identical request again. Hot-run starvation remains possible under continuous changes.
4. Sample time under protection. Recompute the decision against the current winner. An unrelated tail append can preserve the original plan. A forged plan still fails. Install the original receipt, optional run change, identity indexes, schedule, clock floor, count and continuity stamp together. Every fresh determinate answer has a receipt, including `Owned` with no run pointer.
5. Only a fresh confirmed `Applied` with the matching exposure can enter the dispatch callback. Receiver I/O always runs outside the transaction. An interrupted worker can return nothing. Retain the immutable request before submitting.

## Discovery

The [work projection](src/Synaphe/Storage/SQLite/Work.hs) stores a per-run summary and a timeline of reasons at the last mutation and every distinct future wake. The backend derives the timeline with the same `age`, `hints` and `wakes` rules that drive the reference implementation. A write replaces that run's timeline atomically. Clock advancement needs no per-run write. A slot expiry can lead to another wait, a lease expiry to takeover or reconciliation, and a later timer to input processing.

A partial index orders candidate runs by first activation and run ID. Immediate candidates use zero. A second index seeks the next future boundary. The query finishes the current activation group by ID, then seeks later groups. Each call reads at most `min(size,1024) + 1` candidate rows and seeks the current reason for each selected run. No operation bodies are loaded. The cursor binds the store incarnation, authority, epoch, upper run ID, activation cutoff and the last examined key. Cross-run ordering is advisory. Within a run, the current winner is always revalidated.

Follow continuations even on an empty page. Wrap on completion, rescan after new arrivals and bound sleep with polling or a reliable wake mechanism. The cutoff fixes the candidate set for a sweep while returned reasons use the current sample. New work behind the cursor may wait for the next sweep. Continue checking obligations separately for busy runs. This adapter does not schedule workers. A large number of simultaneous live timers increases schedule construction cost inside a write. `NextWork` and evidence queries can still restore one run on a cold handle.

## Failure classification

`submitDetailed handle request` returns `(Write a, Maybe Incident)`. The ordinary `Storage` port retains the existing result type. An incident includes the phase, portable cause, SQLite code when reported, per-attempt proof, optional rollback error and suggested action. Diagnostics never grant permission to dispatch.

| Condition | Result and action |
|---|---|
| Writer acquisition exhausts the shared BUSY budget | `Aborted Contended` and `NoWrite`. Retry the same immutable request. A previous submission may have committed. |
| A reader blocks COMMIT | Retry the same live COMMIT. On exhaustion, a successful explicit rollback proves `RolledBack`. Failed cleanup preserves uncertainty. |
| SQL rejects receipt insertion | `ConstraintViolation`, rollback of the complete batch and recorded SQLite code. Inspect the invariant before retrying. |
| Missing schema, incomplete evidence or wrong epoch | `SchemaMismatch`, `Incomplete` or `Fenced`. Stop service and investigate. |
| Failed acknowledgement after known COMMIT | `InDoubt req` with `Committed` in the diagnostic path. Read `Outcome req`. A recovered Begin stays historical. |
| Commit outcome cannot be established | `InDoubt req` with `Unresolved`. Reconcile from the intact authority and retain uncertainty when reads fail. |
| Kernel returns `Left Busy` from Acquire | A committed lease answer. A later fresh attempt uses a new operation ID. |

There is one bounded allowance of 300 BUSY retries per normal operation. It covers connection preparation, writer acquisition and the same COMMIT. Cancellation propagates. Connections are bracketed and discarded. `StorageFull`, `StorageIO` and `Locked` are distinct from contention. A caller cannot infer rollback from a missing response. [SQLite's transaction rules](https://www.sqlite.org/lang_transaction.html) distinguish retryable COMMIT contention from errors that can end the transaction.

## Continuity and recovery

[SQL.hs](src/Synaphe/Storage/SQLite/SQL.hs) pairs `shop.sqlite` with `shop.sqlite.continuity`. Every managed connection checks DELETE rollback journals, synchronous EXTRA and foreign keys. SQLite [commits the two attached files atomically](https://www.sqlite.org/lang_attach.html) using its [multi-file rollback protocol](https://www.sqlite.org/lockingv3.html). Use real, local files with reliable locking and synchronization. Preserve the files, rollback journals and any super-journal together. Allow SQLite to recover after a worker dies.

Each protected SQL mutation changes a random local stamp through a trigger. The driver copies the final stamp to the witness inside the same transaction. An out-of-band SQL delete dirties the main stamp without updating the witness. Replacing only the main file with an earlier copy produces the same mismatch. An existing handle checks the pair on every operation. Schema cookies guard against unexpected DDL, including manual schema maintenance. Cold reopen also checks physical and foreign-key integrity, replays the authority in order, and compares all bindings, receipts, run heads, work summaries and schedules. A failed check never initiates repair.

**A known restore needs independent evidence.** Quiesce all writers and dispatchers, fence any old workers and establish the latest trusted point before replacing storage. Retain `ResumePoint` outside both databases. It has a Binary instance. The restored files must be at the original absolute path.

```haskell
-- Capture on the intact quiescent authority, never on a suspect copy.
Right latest <- SQLite.resumePoint handle
-- Keep latest in an independent trusted location.
-- After exclusive restoration, supply the independently obtained point.
checked <- SQLite.reopenRestored "shop.sqlite" backend SQLite.Manual (Just latest)
```

A missing point or any mismatch refuses activation. This is exact equality, so even a newer valid file can require investigation. Treat a point as current only with independent proof that no accepted write followed it. When that cannot be established, leave sends disabled. Reconcile the bank order, booking or publication with its receiver before a deliberate recovery decision.

Routine `reopen` assumes uninterrupted custody of the original pair. It cannot detect a coordinated rewind of both files to the same path. Never use it to bypass a restore failure. The witness is a consistency check for managed storage. It provides no authentication against an editor controlling both files, disabled triggers, arbitrary physical corruption or failover. A reset of the epoch field cannot migrate historical records. There is no automatic repair, pruning or power-loss claim.

## Tests

Run `cabal test synaphe-sqlite --test-show-details=direct` from the complete lab. The [suite](test/Main.hs) includes real lock conflicts, explicit rollback, uncertain cleanup, interrupts, guarded replay, timed page scans and incomplete storage. The separate lab adds FX and AI receiver tests with real process termination.
