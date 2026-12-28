# Upgrade to v0.8.12

## From v0.8.11

Upgrade the four packages together to `0.8.12.0`. PostgreSQL authority version 3, SQLite workflow schema 3, requests, receipts and pin encodings remain unchanged. See [two-way handover](evidence/current/compat.log). Finish any pending activation under the original deployment first. Use an independently recorded identity and fresh diagnostic pins for the new build.

The workflow language, shadow result types, ordinary cache default and delivery policies remain compatible. Optional comparisons can now decline a disproportionate generation or an excessive tail before decoding it. Configure a foreground allowance before opening handles. Existing two-argument configuration keeps the built-in floor. Adopt cache hints per handle only after measuring the workload.

The disposable receiver fixture requires new provider state, final decision and retired intent tables, plus the separate handover control file. Recreate disposable fixtures. For existing business integrations, reconcile all exposures against the provider and retain prior final decisions before enabling traffic. Never bootstrap these records by trusting two restored projections. See [receiver continuity](WORKER.md#recovering-an-outbound-packet).

## From v0.8.10

Upgrade the four packages together to `0.8.12.0`. There is no PostgreSQL or SQLite workflow schema migration. [Both directions of handover](recovery/evidence/compatibility.log) preserve the journal. Keep the current deployment and activation identities until a handover finishes. Bind the new build independently and capture fresh diagnostic pins. Shared generation bytes in a controlled compatibility trial give no permission to reuse a real pin across a changed deployment.

Ordinary `Spec` definitions, `comparePrefix` and the existing worker interface are unchanged. The optional [detailed report](SHADOW.md) adds cache accounting, stage and suffix eligibility information. Standalone shadow work may be declined earlier under memory pressure. A failed diagnostic has no service authority. Ordinary verified opens remain independent.

The receiver demonstration adds a separately retained provider log. Recreate only disposable fixtures. For existing integrations, reconcile prior outcomes and transport rows with the authoritative provider before routing. Bootstrapping that evidence from a possibly reverted host or receiver would defeat its purpose.

## From v0.8.9

Upgrade the four packages together to `0.8.12.0`. PostgreSQL authority version 3, SQLite schema 3, manifests and journal bytes are unchanged. The [v0.8.9 and v0.8.10 handover tests](../synaphe-v0.8.10/recovery/evidence/compatibility.log) preserved the original receipts. The subsequent v0.8.10 to v0.8.11 test is retained in the previous release. Finish pending administrative operations under the pinned build before changing it.

Workflow definitions, `Spec`, ordinary `Program spec` construction and workers remain source compatible. Hosts exhaustively deconstructing the trusted `Program` type must handle `Registered` too. Use `programFormat` when only the format is needed. The new [diagnostic](SHADOW.md) is opt-in. Use a fresh v2 capture, immutable build and codec identities and independently retained evidence. Existing v1 generations remain usable by the original diagnostics only.

The disposable receiver example has a new transport journal and witness layout. Recreate the test databases. Production integrators must independently account for outstanding exposures before rollout. Do not initialize a missing witness from restored host data. See [receiver recovery](WORKER.md#recovering-an-outbound-packet).

## From v0.8.8

Upgrade all four packages together to `0.8.12.0`. Authority version 3 and the optional generation encoding are unchanged. The [v0.8.9 compatibility test](../synaphe-v0.8.9/recovery/evidence/compatibility.log) checked both directions of handover with v0.8.8. Use a new deployment identity for a changed build and capture fresh pins. A pin cannot authorize an upgrade or carry a candidate across activation.

Ordinary workflows and workers need no changes. Hosts exhaustively matching `ShadowResult` must also handle `SuffixAgrees runs covered tailCount`. Only `compareShadowSuffix` and `reopenCompared` can report this result. `compareShadow` remains exact. A sampled-time discrepancy can now reject a candidate that previously agreed. See the [host protocol](SHADOW.md).

Use `openActivatedWithCache bytes dsn backend clock release token` to restrict memory while checking the required serving lifetime. Continue to share handles and close them after draining. Process pressure can still cause eviction or prevent installation. The reported cache charge estimates retained state and does not include every live allocation.

## From v0.8.7

Upgrade all four packages together to `0.8.12.0`. There is no required database migration. Version 0.8.8 tested both directions of handover with v0.8.7. Complete pending transitions under the matching release and use a new deployment identity for a changed build. Keep the receiver continuity checks added in v0.8.7.

The public workflow definition, `Spec` and ordinary `Frame tag version bytes` construction and matching are unchanged. Internally frames use packed bytes behind a bundled pattern. Hosts that depend on the exact generic representation or constructor reflection must review that dependency. Exhaustive matches on diagnostic `Phase` must handle `Reconstruct`. Rebuild all hosts against the new packages.

Review [memory and admission](postgresql/README.md#memory-and-admission) before rollout. The larger working set can retain more live heap per handle. Configure process estimates at startup, share handles and close them after draining. Keep the default one-use thresholds unless the host can budget for larger plans. No shadow schema is required for an upgrade. Only the opt-in [experiment](SHADOW.md) needs new host codecs and pin custody.

## From v0.8.6

Upgrade the four packages together to `0.8.12.0`. Workflow definitions, database format, stored requests, resume points and manifests remain compatible. No schema or data migration is required. Keep deployment identity tied to the actual build and finish planned transitions under the matching release.

**Trusted host source change.** Add `W.continuity` to every worker host. It is the first argument of positional `W.Host` construction. Handle `W.ReceiverHeld`, gate all terminal evidence with `W.withReceiver`, and deploy the receiver-side check before resuming service. See [the integration requirements](WORKER.md#receiver-continuity). Preserve the journal and receiver decisions outside any common rollback domain. If prior evidence is insufficient, reconcile first.

Review memory and concurrency limits in the [adapter guide](postgresql/README.md). Drain all views before close. Dispose of unused prepared stops and permits. A retry of a consumed plan can cost a full audit. Across processes, bound simultaneous recovery explicitly.

## From v0.8.5

Upgrade the four packages together to `0.8.12.0`. No schema installation, data rewrite or work-index migration is required. Existing workflows remain valid. Apply the worker change above. Keep the build identity bound to the code, configuration and codecs that produced the point. Complete outstanding planned handovers with the appropriate deployment before changing registrations. Use the original release and ID for historical inspection with a compatible current reader.

Make sure the trusted time source can reach the durable floor before stopping the old primary. Target verification, new activation and pinned opening now reject a lagging sampled clock. Restore the clock and retry the original operation after confirming its status. Never reset durable time or regenerate a required manifest from an uncertain copy. See [historical evidence and readiness](RESTORE.md#historical-evidence-and-readiness).

## From v0.8.4

The SQL schema, version 3 authorities, receipt format and manifest bytes remain compatible. Upgrade all four Haskell packages together to 0.8.12.0. No data rewrite is required. Cold replay now rejects histories that cross an activation with an invalid clock, height or successful grant use. If a copy fails, retain the original evidence and reconcile the history before resuming service. A valid deployment identifier still has to identify the actual registered programs.

## Offline PostgreSQL sources

Keep the source offline throughout conversion. Supply the original, independently retained terminal point, ordered activation bindings and intended deployment. The same procedure covers a source already converted offline by v0.8.4 if the original evidence still matches and no modern handover has intervened.

```haskell
result <- PG.adoptOffline dsn backend clock release terminalPoint reviewedActivations
-- IO (Either PG.AdminFailure PG.Manifest)
```

On success save the returned manifest and the new activation request ID outside the database. Read the bytes back, compare with the result, then follow [offline verification and activation](RESTORE.md) from `verifyOffline`. An interrupted response can be recovered by repeating the same conversion with identical inputs under exclusion. The old bindings, terminal point and ledger are checked on every retry. A change to deployment is a different host decision. The deployment is supplied by the host and first recorded in the modern activation, so retain it independently.

`adoptLegacy` now requires serving mode with traffic stopped. `adoptOffline` requires offline mode. The wrong API returns `Fenced` before changing the store. Neither adoption operation changes the mode. Older sources must complete the work-index migration below first if their authority is still at version 1.

## PostgreSQL administrative history

Fresh installations use `installSchema` and `initialize`. The resulting authority is at version 3 with a recorded origin. Existing v0.8.3 authorities are at version 2. They must be adopted under exclusion before the new client can open them. Old readers reject the upgraded version. SQLite and the two in-memory fixtures require no changes from v0.8.3.

1. On the intact, quiescent v0.8.3 source, preserve an independently held terminal `ResumePoint` plus the complete ordered list of earlier activation IDs and the exact source `ResumePoint` originally used by each. Verify that even an empty list is justified by administrative records. An empty table on a suspect copy proves nothing. If evidence is missing, keep the target isolated.
2. Keep a verified backup. Stop workers and other authority writers. The schema owner needs DDL privileges and access to the shared sequence. Check allocator readiness and recover an unsafe sequence separately under database-wide exclusion. Do not initialize a new authority to make a failure go away.
3. For an offline source use the procedure above. For a serving source run `PG.adoptLegacy dsn backend clock terminalPoint reviewedActivations`. The list has type `[(PG.ActivationId, PG.ResumePoint)]` in oldest-first order. The result is `Either PG.AdminFailure ()`. The original points are binary-compatible. The operation audits the workflow cut, every old source prefix, the exact request bindings, the final incarnation and allocator. It retains all previous records. Only a successful review installs the origin and ledger head and advances the selected authority to version 3 in one transaction.
4. After a lost answer keep service stopped and repeat the same adoption against the unchanged source. A completed upgrade with identical evidence is verified again. A missing, extra or changed historical record fails. Never infer the required inputs from an unverified target. A replaced primary still requires [isolated restore and activation](RESTORE.md). Adoption alone is for a trusted baseline under uninterrupted custody.
5. On the original primary reopen with new clients, discard cursors and preserve a new `restoreManifest` outside the database. Move to the new handover API. Do not use an old full point in place of the new administrative manifest.

[Old writer](regression/OldHistory.hs) · [Adoption tests](regression/Adoption.hs) · [Logical copies](regression/adoption.py) · [Evidence](evidence/adoption.log)

## Earlier v0.8.2 work projections

The work-index migration below upgrades PostgreSQL from version 1 to 2. Keep service stopped and **also perform the version 2 to 3 adoption above** before normal open. Preserve the old external point and administrative history before either step. On SQLite this work-index migration completes the upgrade.

The worker now discovers evidence checks alongside ordinary work. An older valid index can say that the run will never wake again. Opening it as current would either hide recovery or turn a valid database into a corruption report. The explicit migration verifies the original schedule before replacing it. Normal open remains strict.

| Store | Old marker | New marker | After commit |
|---|---|---|---|
| PostgreSQL | `authority.version = 1` | `2` for the selected authority | Same input bindings, journals, tips, resume point, incarnation and serving mode. Discard old cursors. |
| SQLite | Both `user_version` values 2 | Both 3 | Same history and identity. The continuity stamp changes. Record a fresh external resume point. |
| Memory and append-only test driver | Receipt data | Replay with the matching kernel | No persisted SQL work index. Recreate pumps and discard old cursors. |

## Maintenance sequence

1. Keep a verified backup and the external recovery evidence for the original store. Stop workers, intake and administration. Isolate old processes and resolve retained in-flight requests. Keep receiver ledgers and operation keys. A migration cannot revoke an already transmitted message.
2. Use the same definitions, authority, epoch, clock domain and trusted installation as the source. Use the provisioned absolute path and both files for SQLite. Use the schema owner for PostgreSQL and plan a maintenance window across the database. Leave other authorities quiescent during the table locks.
3. Call the relevant function from the matching v0.8.12 adapter. The examples assume the usual qualified imports and an existing `Backend`. Replace `Manual` with the configured clock where appropriate.

```haskell
pgResult <- PG.migrateWork dsn backend PG.Manual
-- IO (Either PG.AdminFailure ())

sqliteResult <- SQLite.migrateWork absolutePath backend SQLite.Manual
-- IO (Either Failure ())
```

4. After PostgreSQL adoption or the SQLite work migration, reopen from a fresh process, check the application identity and recovery point, then start both pumps with empty cursors. For an offline PostgreSQL source, follow the usual offline verification and activation procedure before service. Migration preserves the mode. Establish and retain the new SQLite resume point under exclusion before resuming writes.
5. On interruption or an uncertain commit, keep service stopped. Retry the identical migration under exclusion. An already-current store receives a strict audit with no rewrite. A rolled-back store must pass the complete legacy audit again. A mismatch, missing file, old schema outside this upgrade path, inconsistent clock or absent evidence requires investigation. Never initialize over the source, manually edit version numbers or drop a damaged schedule to force success.

The old reader rejects the new marker, and the new normal open rejects the legacy marker. Keep incompatible workers out of service. Rollback to a backup requires the normal restore, fencing and external reconciliation procedure. Do not rewind a live database after accepting new work.

## Transaction boundaries

[PostgreSQL](postgresql/src/Synaphe/Storage/PostgreSQL/Internal.hs) takes `ACCESS EXCLUSIVE` locks on authority, work and schedule. It verifies all source receipts and projections for the selected authority. The schema constraint allows separate authorities at either version. Inside the transaction it suspends only the two projection triggers that forbid a same-head rewrite, replaces the selected rows, forces deferred checks, re-enables the triggers and compares the entire new projection before advancing the marker. The original provisioning receipt alone cannot establish the projection version. A fresh `installSchema` includes the constraint change.

[SQLite](sqlite/src/Synaphe/Storage/SQLite/Internal.hs) uses `BEGIN IMMEDIATE` and the existing attached rollback-journal pair. It verifies both headers, continuity, replay and exact legacy rows. One commit covers the rebuild, new schedule verification, both version markers and the renewed continuity seal. Keep all existing filesystem and synchronization requirements.

Both operations replay the entire authority and need corresponding time and memory. They assume an intact installation, trusted definitions and operational isolation. They do not prove that the supplied backup is the latest one. The version 3 adoption and activation checks are separate from work-index migration.

## Evidence

[Legacy.hs](regression/Legacy.hs) builds against the unchanged v0.8.2 packages. It creates a hidden exposed attempt and a committed negative reservation receipt. [The supervisor](regression/migrate.py) interrupts each adapter before and after commit and injects an extra schedule row in a separate store. The SQLite damage fixture also updates the witness so the schedule audit itself must detect the error. [Migrate.hs](regression/Migrate.hs) checks the original image, receipt, discovery, late settlement and repeat upgrade. See the [recorded runs](evidence/migrate.log).
