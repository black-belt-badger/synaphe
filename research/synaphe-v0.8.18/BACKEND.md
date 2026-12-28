# Synaphe 0.7.1 · Implementing a storage adapter

[Host walkthrough](STORAGE.md) · [Kernel entry points](src/Synaphe/Storage/Backend.hs) · [Memory driver](src/Synaphe/Storage/Memory.hs) · [External test package](driver-test/Main.hs) · [Conformance laws](src/Synaphe/Storage/Conformance.hs)

An FX fill at revision 6 leaves a booking ready to claim. The relay is still empty. A sleeping worker must find that booking on restart. An AI tool at the same store may already have published. Reading its old authorization must never publish it again. The driver needs to preserve both distinctions without interpreting invoices or approvals.

## What lives where

| Supported module | Client and responsibility |
|---|---|
| Synaphe | Workflow authors define decisions and effects. No changes in this release |
| Synaphe.Storage | Trusted host commands, typed outcomes, queries and dispatchOnce |
| Synaphe.Storage.Program | Host registrations, pinned format, frames and application codecs |
| Synaphe.Storage.Backend | Driver reads, conflict scopes, request checking, decisions, batch accessors, replay and run restoration |
| Synaphe.Storage.Conformance | A driver fixture and repeatable behavioral tests |
| Synaphe.Storage.Memory | Single-lock reference driver, export, reopen, test time and lost replies |

Storage.Kernel, Storage.Types and Storage.Wire are internal modules. Import the public port for its re-exported values. Machine, Prepared, Batch, StoredRun and DispatchInfo have no public constructors on the adapter interface. A driver never needs to construct a workflow session. The [external package](driver-test/synaphe-driver-test.cabal) depends only on base, bytestring and synaphe. It has no source path to the core and uses no Memory handle.

## New in 0.7.1

The supported backend adds `extendRun` and `workSchedule`. The host command and result shapes are unchanged. Storage failures now distinguish `Incomplete`, `Contended`, `ConstraintViolation`, `SchemaMismatch`, `StorageFull`, `StorageIO` and `Locked`. Check exhaustive matches. SQLite exposes additional per-attempt diagnostics outside the database-independent port.

`extendRun backend prefix expected suffix` verifies new contiguous records against a previously checked run. The prefix retains an ordered set of its operation IDs. A suffix cannot reuse one. The caller must pin the same program registry, immutable history and store incarnation. A matching version does not prove that code has stayed identical. Global ownership, cross-run operation identity and completeness still require independent authority-wide checks.

`workSchedule run` computes the kernel's reasons at the recorded floor and at every distinct future wake. The SQLite implementation replaces the affected schedule in the same commit as the run. Its cursor order is by activation and run. Follow empty continuations and wrap the sweep. The in-memory reference keeps its ID-ordered scan. Intra-run ordering is identical.

See the [SQLite recovery procedure](sqlite/README.md) for the two-file layout and host responsibility after a restore.

## One storage decision

1. Bind a Backend to the authority, epoch and installed programs. Authenticate callers before exposing that handle. Keep the immutable Request for recovery. Call prepare to check the binding, force its canonical arguments and get a typed Prepared value. The prepared request carries no right to send.
2. Enter the driver transaction. Protect the current epoch and operationId. Use scopes to see the additional affected keys. Starting covers the business key and sorted resource keys. Admitting covers a global message key and target run. OnRun covers the entire conflicting run state. Protect missing keys as well as existing ones. Independent runs do not require a shared writer when their keys are disjoint.
3. Supply an Access value for this transaction. Each lookup must return the actual protected row or established absence. Driver errors must abort or propagate through the chosen monad. An unavailable projection cannot return Nothing. allocate must reserve a fresh positive Run within this authority. Gaps are permitted. A conflicting or invalid start cannot leak ownership.
4. Execute decide and force its verdict **inside** the transaction. An exact operation hit uses its original receipt without consulting current run eligibility. A changed binding gives Conflict. For a fresh request the kernel reads the affected facts then samples gateTime. Protect all predicates through the commit. The time provider must be trustworthy and monotone, including on restart. A sample below a stored run floor fails closed.
5. For CommitNeeded persist record and changedRun together. A record is mandatory even when changedRun is Nothing. The latter case includes a load or an ownership conflict. Use imageOf to maintain derived indexes. Persist runHead with any installed run, and keep enough ordered records to reconstruct that head. Update the ownership and message indexes with the same atomic visibility. A lagging work projection needs catch-up and a guaranteed rescan.
6. Confirm commit before reporting Applied. If the driver cannot tell whether the transaction committed, return InDoubt with the original request. A historical receipt lookup or a retried RPC reporting success cannot establish a fresh invocation. Reserve Aborted for a proven no-write result. Driver lock contention is distinct from a committed Busy denial.

The essential signatures are below. The type parameter on Batch preserves the command's answer type.

```haskell
prepare    :: Backend -> Request a -> Either Failure (Prepared a)
scopes     :: Prepared a -> Scope
decide     :: Monad m => Access m -> Prepared a
           -> m (Either Failure (Verdict a))
answer     :: Batch a -> a
record     :: Batch a -> Record
changedRun :: Batch a -> Maybe StoredRun
restoreRun :: Backend -> RunHead -> [Record] -> Either Failure StoredRun
extendRun  :: Backend -> StoredRun -> RunHead -> [Record] -> Either Failure StoredRun
workSchedule :: StoredRun -> [(Time,[Reason])]
```

| Decision | Driver behavior |
|---|---|
| Left failure | Roll back. Report Aborted only after establishing no write |
| Right Conflict | Return BindingConflict |
| Right (Duplicate value) | Return Replayed value |
| Right (CommitNeeded batch) | Commit the complete batch. On confirmed fresh success return Applied (answer batch) |

The driver decides whether a failure is recoverable and whether to retry. No external call belongs in this transaction. In PostgreSQL Read Committed, acquire a per-run lock separately before reading the other protected rows in fresh statements. In SQLite, end the speculative reader and use a short writer transaction. The current checked Publish recomputes the plan under protection, preserving the existing forged-plan check. It still needs measurement before optimizing a durable writer.

## Recovery has two levels

A workflow revision counts accepted turns. A RunHead counts every installed record for one run, including a lease, admission, stale write or rejection. An authority-only result has no run head. Keep these coordinates separate from sequence numbers, timers, storage offsets and fences. Never use a whole-log version change as the sole reason to discard a still-winning plan.

**Full replay** reads ordered records against earlier authority-wide indexes. replay verifies prior bindings and reproduces the original decision, recorded time, result, witness and head. It reuses recorded run IDs even when allocation was sparse. It never samples a new time or allocates a new ID. Memory uses this path and checks the global test clock and archive header.

**Exact membership in v0.8.6.** A driver can call `replayWithSeen seen backend access record` when the audit has an exact set of every operation ID in the previously verified authority prefix. The supplied predicate must report membership for the current record before insertion. Include no-change and rejected outcomes. Add the ID only after verification succeeds. The ordinary `replay` entry point implements this predicate through `operationAt`. Keep full receipt access for `decide`, `Outcome` and retry binding checks. A per-run set, approximate filter or current database index containing later rows cannot implement this contract.

**Run restoration** takes the trusted head and its chronological prefix, starting with creation. restoreRun checks authority, epoch, record positions, operation identities, clock progression and deterministic evidence. A missing final entry is detectable only with an independently known head. The caller must enforce global uniqueness and completeness. The external test package rebuilds its indexes from an intact byte log on every operation. This intentionally expensive fixture demonstrates a different storage layout. It cannot detect loss of an entire suffix when the caller has also lost its high-water mark.

Neither path dispatches. Recovery requires pinned programs and codecs. The binary format is for trusted lab data. Canonical encoding does not provide authentication, general migration or protection against arbitrary changes that reuse a version tag. [Nine historical frames](test/StorageGolden.hs) check semantic meaning for both applications. The approval negative control swaps the codec in both directions. Its round trips still pass while the historical meaning fails.

## Host changes

**Locate key** returns the existing run and pinned Format. Use that version to rebuild and compare the entire intent with Business. Locate alone is insufficient to establish input equality. StartOrLoad still conflicts on changed definitions, inputs or resources.

**NextWork run** returns one advisory recommendation. Process names the selected trigger. Fetch NextPlan and submit Publish after checking the returned plan. ClaimEffect carries the current Rev and label. LeaseAttempt identifies one presently available attempt. WaitUntil gives the earliest known future tick when blocked. CheckReceiver prompts an evidence check. NoWork, RunComplete and InspectFault separate an idle workflow, completion and a fault. A new message can invalidate a wait, and an external proof can arrive before expiry. Continue sweeping and revalidate every submission.

ReadTurns uses an exclusive revision cursor, with Rev 0 preceding the first accepted turn. ReadObligations uses an exclusive label cursor with Nothing for the first page. Both require positive limits. Obligations are a live view and may change between pages. Rescan when draining them. ByRun remains available for diagnostics. The public work response is bounded in item count. Memory still uses linear indexes, full per-run images and full sweep calculations. SQLite pages candidates from derived indexes. An indexed backend can use the exported work, hints and wakes rules over adequate live state.

**Dispatch** now qualifies Grant with its authority. Begin persists Exposure containing the matching grant, revision, immutable job bytes and send cutoff. Only a fresh matched Applied success enters the DispatchInfo callback. The stable OperationKey contains authority, run and the single-use label. It excludes the worker, epoch, fence and attempt. The receiver adapter maps it to the external business key when appropriate. The publisher or bank still enforces the real deadline, permissions and deduplication. The host can misuse or retain a callback value in Haskell. This boundary cannot guarantee exactly-once external I/O.

## Conformance and limits

A Factory opens a clean isolated authority with the requested test programs and clock at zero. Its Driver supplies a Storage IO handle, controlled tick, an interruption on either side of commit, and restart from stored data. Scope resource cleanup around the continuation. Use the same conformance function as the [Memory fixture](test/StorageSpec.hs) and [external driver](driver-test/Main.hs).

The nine groups cover the nine commands and receipt recovery, duplicate submission races, cancellation and timer priority, overlapping ownership and lookup, worker selection and takeover, lost NoRepeat authorization, and stable inbox publication across a tail append, worker progress and abandoned recovery leases. The independent package additionally instruments lookup order, restores sparse run IDs, and rejects broken prefixes. The [three-process example](examples/StorageDemo.hs) exercises the real FX and AI programs on Memory. Those application examples are separate from the generic adapter laws.

**Compatibility.** Use Storage.Program for registrations, update Grant and Exposure patterns, and accept DispatchInfo in dispatch callbacks. The original Memory version 1 layout is rejected with Incompatible. Keep the old lab to read those bytes. The new Memory archive is version 2 and its individual records use schema 1. Application frame compatibility is tested separately.

**Durability.** The [SQLite adapter](sqlite/README.md) adds a durable local implementation with [process-death tests](CRASHES.md). The two original reference adapters are volatile. Memory survives a deliberate export and restart. The external fixture retains bytes in process. Neither suite proves power-loss durability, database crash safety, distributed fencing, unbounded progress or a production throughput target. An actual SQL adapter needs process-kill tests, genuine lock and isolation races, durable epoch ownership and verified restart behavior in addition to these laws.
