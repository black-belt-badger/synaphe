# synaphe-postgresql 0.8.14.0

A PostgreSQL adapter for the trusted host interface in `synaphe-0.8.14.0`. The reference release uses GHC 9.10.3, postgresql-simple and PostgreSQL 17.12.

## Shared cache policy

`reopenWithSharedCache` and `openActivatedWithSharedCache` accept an estimated byte allowance and bounded run preferences. Ordinary replay verifies all histories. The policy reserves space for several whole histories and can retain one verified earlier prefix. The testing API `cacheHeads` reports installed steps and estimated charges.

`inspectSharedPrefix bytes hints tailLimit` in `Synaphe.Storage.PostgreSQL.Shadow` compares the same shared policy at the sampled cut. The remaining arguments match `inspectPrefix`. A missing earlier image is reported as `CacheNeedsReplay`. All reconstructed state stays in shadow mode.

## Upgrade to v0.8.12

`configureRecoveryWithReserve scratch resident foreground` protects capacity for ordinary work at diagnostic admission. An admitted optional reservation must fit half the total and leave at least the greater of 1 MiB and the foreground setting free. Reconfiguration requires idle recovery and cache accounts. These estimates do not cap RSS.

`reopenWithHints bytes runs` and `openActivatedWithHints bytes runs` take the remaining arguments of their matching cache-budgeted opens. They prefer the first 128 IDs during fully verified priming. At the 128-entry limit a bounded list of recent misses defers the first cold read when room permits. Each deferred ID costs an estimated 256 bytes. Default opens still admit the first miss. Activation checks, cache limits and the atomic resident ledger apply in both modes.

The v2 reader checks size and scope before materializing a candidate. An ineligible candidate releases its share before mandatory replay. Ordinary opens retain their scratch charge through cache installation.


The optional `inspectPrefix` diagnostic checks a proposed cache against ordinary priming and reports a failure stage. It never installs that cache. All standalone shadow operations together may occupy one of the two bulk slots. Each must leave at least half the process scratch capacity and at least 1 MiB for ordinary recovery. Insufficient capacity can cause `Left Contended` before a comparison runs. Capture holds one continuous reservation and verifies publication in 1 MiB slices.

The `Synaphe.Storage.PostgreSQL.Shadow` operations `capturePrefix` and `comparePrefix` are optional diagnostics for modern histories. Construct a `PrefixRequest` from one list of typed registrations, the actual deployment and bundle, and the required lifetime. An optional exact terminal manifest is mandatory once supplied. Capture checks the full replay. Comparison runs the independent fold first and always requires the ordinary audit to succeed before reporting any result. It cannot open a serving handle. Retain all journal, activation and receiver evidence. Install no new schema for ordinary service.

v0.8.4 through v0.8.11 databases already use the required authority version 3. No SQL or wire-format changes are needed. Replay now checks grant use, height and clock at every modern activation boundary. For an offline v0.8.3 authority call `adoptOffline dsn backend clock release terminalPoint reviewedActivations`. Keep the returned manifest independently and verify it before activation. Retry with the identical retained inputs after an uncertain response. The serving-only `adoptLegacy` rejects offline sources.

The driver requires authority version 3. Fresh installation includes [lineage.sql](lineage.sql) and records an origin per authority. A serving version 2 primary must use `adoptLegacy dsn backend clock terminalPoint reviewedActivations` under exclusion. Supply independently retained evidence for the final v0.8.3 point and every earlier `(ActivationId, ResumePoint)` in order. Never guess an empty history. Keep older activation receipts intact. Missing evidence blocks adoption. A version 1 authority must first run `migrateWork dsn backend clock` to reach version 2, followed by adoption. An ambiguous upgrade can be repeated against an unchanged source with identical evidence. See the complete lab's migration guide.

Fresh `installSchema` installs [the handover extension](handover.sql) in the original installation transaction. On an existing v0.8 authority, provision the extension once with `installHandover dsn` using the trusted schema owner before using maintenance. `checkHandover` verifies the separate installation receipt and expected columns. `checkSchema` retains its original meaning for the original schema. After an ambiguous administrative commit verify the appropriate postcondition. Never treat a missing answer as permission to overwrite the database. Keep activation and handover installation writes restricted to maintenance credentials.

## Historical activation and readiness

`inspectActivation dsn currentBackend clock originalRelease required activationId` returns `Either Failure ActivationEvidence`. A full replay with the current registrations and exact original ledger binding can establish `CurrentServing`, `CurrentOffline` or `ActivationSuperseded` even after adding a new workflow type. `NotRecorded` is conditional on proven lineage. A failure leaves the question unresolved. No result conveys a serving token. The stricter `checkActivation` retains registry and allocator checks.

The target must sample time at or above the durable floor at verification, fresh activation and pinned open. `checkReady handle` checks current identity, mode, allocator and clock on a previously verified handle. Use it before routing traffic. Historical replies do not require a live time sample.

## Administrative operations

**Host API change.** `installSchema`, `initialize` and `advanceTo` now return `Either AdminFailure a`. Successful patterns are unchanged. Handle both forms of failure before recompiling hosts that consumed `Left Failure`. This adapter uses the tested `postgresql-simple` 0.7 family, `postgresql-libpq` and `random`. Its isolated [COMMIT primitive](src/Synaphe/Storage/PostgreSQL/Policy.hs) inspects the actual libpq command tag using a package-internal execution function. Recheck that integration on dependency upgrades.

## First use

Provision [schema.sql](schema.sql) once per database with a trusted owner using `installSchema`. The driver accepts a libpq connection string as a strict ByteString. Supply it from trusted configuration. Use a protected connection to the writable primary. The package ships the SQL through Cabal’s data-files mechanism.

```haskell
{-# LANGUAGE OverloadedStrings #-}
import Synaphe.Storage
import Synaphe.Storage.Backend (Backend(..))
import qualified Synaphe.Storage.PostgreSQL as PG

-- Provision once on a fresh database.
Right () <- PG.installSchema provisioningDSN
let backend = Backend (Authority "shop") (Epoch 1) programs
Right handle <- PG.initialize provisioningDSN backend PG.Manual 4
Right () <- PG.advanceTo handle 4
Right page <- discover (PG.storage handle) Nothing 20
PG.close handle

-- A replacement process with the same authority, epoch, clock and definitions.
Right replacement <- PG.reopen hostDSN backend PG.Manual
Right pageAgain <- discover (PG.storage replacement) Nothing 20
PG.close replacement
```

These are success patterns for a lab. Check errors explicitly and bracket production use. Set the journal count when creating the authority, from 1 through 64. Widths 1, 2, 4 and 8 have executable coverage. There is no online resize. Different authorities can share a database and reuse logical identifiers. Their numeric run IDs are opaque and allocated from a database sequence. Gaps are normal.

The host owns each handle and its bounded connection pool. Share a handle among local threads and drain all operations before `close`. At most 16 connections are checked out per handle. Ordinary reads and writes share 14 concurrent places. Explicit `observe store (Outcome request)` can use the remaining capacity. A duplicate `submit` still uses ordinary admission. Other clients, total database capacity and network failures can still delay evidence queries. A failed operation discards its connection. Closing a drained handle clears its cache, including ordinary views made with a different retry budget.

## Memory and admission

The default handle targets 1 GiB of estimated retained heap across at most 128 prefixes. Each prefix costs eight times the larger of its receipt body bytes and 320 bytes per step. The per-prefix limit is 64 MiB **before** multiplying by eight. Newer small runs get up to 8 MiB of protected cost units. Other entries share the remaining capacity in recency order. An oversized history can keep its largest fitting verified base and reload the suffix on each miss.

`reopenWithCache heapBytes dsn cfg clock` selects a per-handle allowance. For a required activation, use `openActivatedWithCache heapBytes dsn cfg clock release token`. Zero disables caching. `configureRecovery scratchBytes cachedBytes` sets process allowances when both counters are empty and returns whether the change succeeded. Call it during startup. The defaults are 4 GiB of estimated replay work and 2 GiB of aggregate retained cache. A positive scratch allowance and a nonnegative cache allowance are required. The process charge is shared by views. Candidate selection can reuse the existing charge plus uncommitted process capacity. The policy survives a temporary reduction in available space. Concurrent admissions can consume space between selection and installation. Completed reconstruction tickets are removed strictly. A refused cache admission leaves the previous entry intact. Close every drained handle. A finalizer is only a fallback.

During a full scan, reserve the larger of 12,288 bytes per indicated row or 24 times the combined operation key and body sizes. Run misses charge 8,192 bytes per suffix step. Insufficient capacity can return `Contended` with no SQL conflict. A single history larger than the configured estimate needs a larger budget. Monitor `Reconstruct` separately from lock waits. Estimates are workload dependent. Unusual payloads, post-scan verification, caller-retained results, commit preparation, GC, library allocations and server memory still require headroom. There is no hard RSS limit.

Bulk audits and run reconstruction each have a separate process-wide gate with two active and up to 64 queued operations. Standalone shadow work passes through an additional gate first, with one active and up to 65 queued operations. At most 128 participants share or lead active misses per handle. Excess work can return `Contended`. A waiting caller consumes no SQL session. Gate counts do not bound completed handles, unused plans, total process memory or independent processes. Share handles, stagger open and maintenance jobs, and supervise retries with backoff.

Use `Manual` and `advanceTo` for controlled simulations. A live host may supply `Sampled "shop/ticks-v1" trustedTime`. Every worker must agree on domain, units and a trustworthy monotone time provider. Time is sampled after the relevant lock waits. Regression below the visible durable floor fails closed on a fresh decision. Historical receipts do not consult the live clock. A stored floor cannot detect all clock faults or guarantee the time of a physical COMMIT. The receiver enforces its own execution cutoff.

## Provisioning and administrative uncertainty

```haskell
-- An IO action in a trusted, serialized administrative procedure.
advanceChecked :: PG.PostgreSQL -> Time -> IO Bool
advanceChecked db target = do
  result <- PG.advanceTo db target
  case result of
    Right () -> pure True
    Left (PG.AdminRejected incident) -> fail (show incident)
    Left (PG.CheckPostcondition _) ->
      PG.clockAtLeast db target >>= either (fail . show) pure
```

Import `Time` from `Synaphe`. A false result means the condition has not been established. Keep the affected operation fenced until resolved. `AdminRejected` proves this attempt did not commit. `CheckPostcondition` preserves ambiguous or confirmed-but-unacknowledged completion. An interruption can also leave no reply. Resolve under exclusive administrative control on the proven primary.

| Operation | Positive postcondition |
|---|---|
| `installSchema dsn` | `checkSchema dsn` confirms the exact packaged DDL was recorded atomically by the trusted installer. It cannot certify subsequent privileged edits |
| `initialize dsn cfg clock width` | `checkInitialized dsn cfg clock width` reopens, checks the configuration and complete authority, verifies the expected width and returns a handle. Close it when finished |
| `advanceTo db t` | `clockAtLeast db t` waits under a shared authority lock and checks the durable manual clock and journal floor |

A positive result establishes the required state. A concurrent administrator could have established it. A negative result or an unavailable primary calls for reconciliation. Never use a missing receipt as permission to overwrite an existing installation. Administrative operations have no automatic retry loop.

## Protected writes

[Internal.hs](src/Synaphe/Storage/PostgreSQL/Internal.hs) implements the nine commands with `K.prepare`, `K.decide` and the kernel’s canonical records. [SQL.hs](src/Synaphe/Storage/PostgreSQL/SQL.hs) manages sessions, authority fencing, typed byte encoding and local contention. [Work.hs](src/Synaphe/Storage/PostgreSQL/Work.hs) maintains indexed recommendations.

1. Use a short read-only repeatable-read snapshot. Check authority, mode, incarnation, epoch, durability and journal directory. Resolve historical requests first. Capture the exact step and binding and release SQL. A miss can join an overlapping reconstruction on the same handle, run and step. Read at most 512 immutable receipts at a time through the captured step. Check authority and incarnation on each page, continuity and canonical operation binding on each row, and validate with `restoreRun` or `extendRun`. Each caller checks its own binding. Cancellation wakes followers for re-election.
2. On a receipt miss, local contenders queue on that handle by verified run or, for starts, by canonical business key. Each still keeps its own request and result. The next local writer can use a newer verified prefix. No SQL connection is held while waiting locally. A cancelled waiter releases its registration. All actual decisions still run under PostgreSQL protection.
3. Enter a read-committed transaction and take `FOR SHARE` on the authority row. Take the operation guard first, then the business key and sorted resource identities, or the message identity and actual owner run, or the target run. Cover missing identities with insert-if-absent guard rows followed by a separate locking statement. Read mutable facts in new statements after waiting. Check `RunHead` under the run lock. A mismatch releases the writer before reloading the suffix.
4. Reserve a journal only at `gateTime`. One journal uses a blocking row lock. Multiple journals rotate the preferred starting point and select one free row with `FOR UPDATE SKIP LOCKED`. An empty result after verifying the directory means temporary saturation. Release and retry with bounded backoff. Never skip a run’s inbox head. Read all committed tips in a new statement. Assign the selected position plus one and a logical height above the maximum visible height.
5. Install the complete receipt, optional run change, owners, messages, work, schedule and selected tip together. Verify affected row counts and deferred constraints. Only a confirmed first commit yields `Applied`. A committed workflow denial such as `Busy` or `Stale` is evidence. A database contention failure has no such receipt.

Canonical indexed identity bytes are limited to 1,500 bytes. Time, IDs and counters stored numerically are bounded by signed 64-bit SQL values. Guard rows and all operation history are retained. The host must bound payloads, resources, registry code and input sizes independently.

## Reads, failures and dispatch

`discover` uses an indexed activation key, current reasons, future wakes and a continuation bound to the authority, incarnation, epoch, sweep cutoff and upper ID. Pages are capped at 1,024 candidates. Follow empty continuations and wrap completed sweeps. Poll again after new work or a wake. Recovery and historical reads use the primary. A hint cannot authorize a callback.

With `Sampled`, point queries that age a run (`ByRun`, `NextWork`, `NextPlan`, timer and page queries) verify the prefix outside the lock. A short read-committed transaction then locks the authority and the run `FOR SHARE`, checks the exact head, reads the committed time floor and samples the clock. It releases SQL before deriving the answer. Changed heads must reload. Missing runs are observed at the initial snapshot. Manual point queries take time and head from the original snapshot and reconstruct only through that immutable step. These are point observations. Discovery remains advisory. Even a current plan can become stale before `Publish` and every authorization is revalidated.

## Deadlines and retry evidence

```haskell
let fast = PG.withBudget (PG.RetryBudget 8 750000) handle
(result, report) <- PG.submitReport fast request
print (PG.attemptsMade report, PG.elapsedMicros report,
       PG.endReason report, PG.contentions report, PG.lastIncident report)
```

The view shares the underlying pool, queues and cache. Close the underlying handle once after draining all views. The default is 33 total attempts and 6,000,000 microseconds. A nonpositive limit stops before entry. The first limit reached ends automatic work. The budget governs submissions and ordered sampled point observations. Cold open, administration, discovery, ordinary snapshot reads and receiver I/O are separate operations. Configure libpq connection timeouts independently. The timer includes local waiting, prefix preparation, SQL work and backoff. Foreign calls, scheduling and safe cleanup may delay return. A client timeout cannot undo a server commit.

`submitDetailed` retains its old result shape. `submitReport` also retains every contention, including a final miss and those before eventual success. `CompletedCall` means the call produced a normal answer, including a duplicate or conflict. `FailedCall`, `DeadlineExpired` and `AttemptLimit` provide different termination reasons. The portable `Write` is authoritative for dispatch. A report never authorizes a callback.

| Observation | Action |
|---|---|
| `HeadMoved` | Recheck the latest verified prefix and all predicates. Route busy runs preferentially to one dispatcher |
| `NoFreeLane` | Release SQL, wait with jitter, reduce fresh load if persistent |
| `LockUnavailable`, `Deadlock`, `SerializationFailure` | Restart from preflight only after a definite abort. Diagnose blocking or lock order if repeated |
| SQLSTATE `57014` | Query cancelled. Explicit cancellation and a server timeout may share this code. No automatic retry |
| `NoCommit` | This attempt did not commit. Other attempts may already have succeeded |
| `Unresolved` or an acknowledgement failure with `Committed` | Treat the portable answer as `InDoubt`. Query the identical request on the current primary |

Only definite aborted contention is retried. Retries sleep outside SQL and local turns, with full jitter and an exponentially increasing ceiling capped at 25 ms. Per-transaction lock and statement timeouts on the protected path are also shortened to the remaining budget. A supplied sampled clock must be bounded and non-reentrant. Cancellation propagates and may give no reply. Persist the original request before submission. `NotObserved` can precede a later visible commit. Preserve the operation ID, epoch, arguments and receiver key. Stop on changed binding.

Keep `dispatchOnce` at the trusted boundary. Only a newly confirmed matching `Begin` can enter a callback. External work runs outside the database transaction. A recovered success is historical. Reconcile a `NoRepeat` exposure at the receiver. Preserve the external operation key on permitted retries. PostgreSQL cannot make the bank or publisher part of its local commit.

## Recovery and operational assumptions

Cold open reads one consistent snapshot, checks the fixed directory and all positions, and validates every record against the shared kernel in `(tick, height, lane, position)` order. All required dependencies use guards held through commit. A conflicting successor sees a strictly higher available height and a nondecreasing clock floor. Independent concurrent operations can tie. This ordering is for reconstruction. A later commit can sort before an already visible unrelated record. Never use a height, sequence value or replay tuple as a forward-only change cursor.

The audit checks canonical operation IDs and run steps, empty and occupied journal tips, complete run prefixes, business bindings, owners, inbox entries and the exact work recommendations in both directions. It includes negative receipts with no run pointer. Replay incrementally indexes prior operations, business starts, resource ownership and message owners. A message hit resolves its current disposition on the verified owner run. After verification the handle primes the shared cache described above. Cold audit is deliberately exhaustive and holds a read snapshot while rebuilding the indexes. Budget for memory, read time and PostgreSQL vacuum pressure on large stores.

Keep schema ownership and table maintenance separate from ordinary clients. The driver assumes all holders of SQL writer credentials follow the protocol. Use a dedicated schema owner and keep DDL, TRUNCATE, replication privileges and direct privileged SQL away from hosts. Only the trusted host should access the storage role. Its logical authority handle is an application boundary. Deploy separate credentials or databases where tenant isolation is required. The supplied schema revokes public access, rejects destructive changes to immutable records and bindings, protects current schedules and validates step progression. It does not install site-specific roles or authenticate arbitrary SQL edits. Under exclusive maintenance, drain workers, set the authority offline and invalidate old handle incarnations before reactivation. Check full recovery before admitting traffic.

## Offline restore and activation

[Maintenance implementation](src/Synaphe/Storage/PostgreSQL/Maintenance.hs) · [Handover DDL](handover.sql)

`reopen` assumes uninterrupted custody. PostgreSQL's old comparison-only operation is now named `reopenAtPoint`. Use the following maintenance sequence for a known restore.

For a planned stop, `prepareStop source release` returns the manifest and an opaque plan. After independent retention and read-back, use `takeOfflinePrepared plan required`. Both this plan and the target permit can reuse local pure results after exact comparison of the entire history under exclusion. They always recheck current projections, activation records and allocator state. Default retention stops above 16,384 receipts or 16 MiB of keys and bodies. Pass a leading byte allowance to `prepareStopWithBudget` or `verifyOfflineWithBudget` to replace those thresholds. Zero forces fresh replay. Capacity refusal also selects full replay. Each first attempt clears the corresponding retained replay. A retry performs full checks. Drop unused plans promptly. The original full-replay source path remains available.

1. Quiesce the source and preserve `restoreManifest source release` independently. The release is a `Deployment` containing an immutable build identifier. Use `manifestBytes` and `readManifest` for transport. Verify the retained bytes before stopping. Keep the activation ID bound to this manifest outside the database.
2. Use `takeOffline source required` for a planned stop. For a serving-mode backup, first isolate it externally and use `isolateRestored dsn backend clock release required`. Prevent all other copies from serving.
3. Call `verifyOffline dsn backend clock release required`. A permit carries no serving port. `activate permit activationId` repeats verification under exclusion and commits the new incarnation, activation receipt and administrative head together.
4. Resolve uncertainty with `checkActivation dsn backend clock release required activationId`. A missing answer never proves rollback. Use the original evidence. `openActivated dsn backend clock release token` verifies the actual target and covered prefixes through a complete current replay. Legitimate later extensions are allowed. A replaced token cannot serve.
5. Discard old clients and cursors. A previous unstarted grant cannot start a send through the successor. Historical results, earlier possible execution and obligations survive. Keep independent receiver deduplication and operational fencing.

[The verifier](src/Synaphe/Storage/PostgreSQL/Lineage.hs) checks every ledger link and every covered journal prefix. The compact manifest is limited to 64 KiB. Prior v0.8.3 bindings remain full points. The run allocator check requires read access to the shared run sequence and all run IDs. It checks a noncycling, unit-increment, cache-one sequence and a safe next value across all authorities. It never advances or resets it. Modern transitions serialize administrators, lock the target row and defer database-wide writer exclusion to the final allocator check and change of mode. Drain the target first. Legacy adoption and DDL retain broader exclusion. Both status lookups run in read-only snapshots. Replay remains exhaustive. Plan for memory, snapshot duration, privileges and service downtime. An intact older copy cannot establish that newer writes were never acknowledged.

## Tests

Use the complete Synaphe v0.8.12 lab’s `bash verify.sh`. Its disposable local PostgreSQL cluster provisions a database for each conformance group. The Cabal test expects the supervisor’s `SYNAPHE_TEST_JOURNALS` and private libpq environment. Never aim the test harness at a shared service. `Synaphe.Storage.PostgreSQL.Testing` exposes barriers and instrumentation solely for these tests.

## Shadow checkpoints

The optional `Synaphe.Storage.PostgreSQL.Shadow` module captures a candidate in a separately installed schema. `compareShadow` is exact. `compareShadowSuffix` also checks certified suffixes within one lifetime. `reopenCompared` pairs the comparison with a fully audited unpinned open. It requires trusted host codecs, an independently retained pin and exhaustive reference replay. Only the ordinary audit can populate the returned handle. The candidate produces agreement or fallback diagnostics only. No ordinary open consults this schema. See SHADOW.md in the complete release for setup, limits and custody requirements.
