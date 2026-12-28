# PostgreSQL restore contract · v0.8.12

[Release](README.md) · [Upgrade](MIGRATION.md) · [Manifest and verifier](postgresql/src/Synaphe/Storage/PostgreSQL/Lineage.hs) · [Administrative transactions](postgresql/src/Synaphe/Storage/PostgreSQL/Maintenance.hs) · [Logical restore tests](regression/ledger.py)

Suppose a bookshop has already asked its bank to buy currency. The bank may have acted. A restored database with a perfectly valid but older journal can appear to have no such order. Verification needs an independently retained statement of which history must be present.

The [optional prefix comparison](SHADOW.md) cannot authorize service. A pin identifies a historical generation. Even an active lifetime can have two divergent restored copies. Use the independently retained terminal manifest under exclusion when selecting the copy, then verify the required activation and receiver custody separately. Supply the terminal manifest to the diagnostic only when comparing that exact cut.

## Before resuming external actions

A verified authority does not prove that the bank, tool or publisher retained its own state. Independently validate the receiver identity, delivery journal, decisions and pending packets. Keep effects and terminal refusals on hold during uncertainty. Fence other receiver copies, repair from authoritative evidence and reconcile prior exposure under the original operation key. See [receiver continuity](WORKER.md#receiver-continuity).

## What to retain

A `Manifest` is a versioned commitment to one audited source cut. Keep it outside the database being restored, in trusted, durable storage, together with the intended deployment, activation request ID and recovery procedure. Preserve an acknowledged publication record or read back the bytes before proceeding. After an uncertain external write, compare the exact bytes under the same key. The library provides canonical bytes and a decoder. The host chooses and operates the independent store.

| Fact | How it is checked |
|---|---|
| Authority, epoch, clock domain and journal width | A domain-separated digest binds these immutable fields. The source incarnation and logical time floor are explicit. |
| Program registry | A digest binds the sorted canonical registered formats, including unused registrations. `Deployment` carries a mandatory host-supplied build identifier of 1–1,024 bytes. Use an immutable release identity. A program's format alone cannot identify its future behavior. |
| Journal contents | Each lane starts from a lane-specific seed. Each position commits to its predecessor and complete canonical receipt row. A tip includes lane, position, height, time and digest. The audit checks contiguity, all receipts including negative outcomes, and exact projections before accepting a cut. |
| Activation history | An installation origin seeds the chain. Each link commits to the preceding digest, exact request ID, source UUID, target UUID and stored source evidence. The manifest includes the count and terminal digest. The local lineage row stores the origin, legacy boundary, depth and head. |
| Capacity | A modern activation stores the canonical manifest bytes with a 64 KiB ceiling. Authority width is limited to 64 lanes. The external request key must fit the existing 1,500-byte indexed-key bound. Old full points are retained unchanged. |

The journal rows are the retained immutable data. Manifests share those rows. No recursive copies of prior manifests or receipt bodies are needed. SHA-256 commitments are computed with `cryptohash-sha256`. A digest alone does not authenticate a backup, a build or a user. Treat the independent copy and its provenance as trusted inputs.

A quiescent activation is a boundary in replay order. Each first uncovered lane entry must have a height strictly above the maximum covered height and a clock at least equal to the cut floor. Later entries on that lane inherit both facts by monotonicity. This check is specific to an activation after draining writers. A live read can still miss a concurrent commit on a different lane.

The verifier starts at the recorded origin and follows source-to-target edges. It rejects missing, extra, duplicate, disconnected or cyclic edges, an incorrect terminal incarnation, changed ID bindings, a changed head or a missing covered prefix. It verifies nondecreasing lane positions and clock floors through every activation. It compares all referenced lane digests against the current audited history. New receipts may extend any lane. Within one lifetime a later commit on another lane can sort before an older receipt in the global replay order.

## Planned handover

Use the functions in `Synaphe.Storage.PostgreSQL`. The following illustrates a successful path. Handle each `Left` and IO interruption explicitly. The two retention functions represent host infrastructure.

```haskell
let release = PG.Deployment buildId
    key     = PG.ActivationId requestId

Right (sourceCut, plan) <- PG.prepareStop source release
retainExternally key (PG.manifestBytes sourceCut)
retainedBytes <- readBackExternally key
Right required <- pure (PG.readManifest retainedBytes)
unless (required == sourceCut) (fail "external evidence differs")
Right () <- PG.takeOfflinePrepared plan required
-- Copy the quiescent database and keep both installations isolated.
Right permit <- PG.verifyOffline targetDsn backend clock release required
Right token <- PG.activate permit key
Right service <- PG.openActivated targetDsn backend clock release token
Right observedTime <- PG.checkReady service
```

1. Stop intake, dispatch and other writers. Drain outstanding operations and account for external calls already in flight. Isolate other copies. Share the same backend identity, epoch, release and clock domain with the target. For a sampled clock, ensure the host can supply time at least as high as the durable floor.
2. Capture and retain the manifest. `takeOfflinePrepared` repeats the checks under exclusion. If the plan has been discarded, use `takeOffline source required` with the original retained evidence for a full replay. A changed source invalidates the planned stop. If a copy was captured while serving, first isolate it externally, then use `isolateRestored targetDsn backend clock release required`. Never create required evidence from the suspect copy.
3. `verifyOffline` returns an opaque permit without a serving port. `activate` rechecks history, projection, ledger, allocator and source cut under exclusion. One commit rotates the incarnation, records the activation and advances the chain. Repeating the same successful request returns its live target. A changed binding fails.
4. On an uncertain activation response, keep traffic stopped. Call `checkActivation targetDsn backend clock release required key`. `Active token` permits the pinned open. `Replaced` is historical. `NotSeen` does not prove rollback. Preserve the original request, confirm custody and repeat verification before retrying. An integrity or readiness error leaves the outcome unresolved for the operator. Never switch to a new ID to bypass it.
5. `openActivated` audits the current database, verifies the named receipt and source prefix, and checks the actual serving incarnation in the same snapshot. A sampled clock must meet the current floor before the handle is returned. A subsequent handover fences that handle. Discard old clients and cursors. Resume traffic only on the confirmed primary.

`reopen` is for uninterrupted custody. The previous comparison-only PostgreSQL `reopenRestored` is now named `reopenAtPoint`. `resumePoint` retains its old wire representation for exact local comparisons and legacy adoption. Neither comparison is an activation ceremony. A later disaster needs an independently justified new cut. An old activation token cannot rule out loss of newer acknowledged writes.

## Historical evidence and readiness

Use the original release, manifest and activation ID when resolving a lost response. Supply a backend that can replay the entire current history, including workflow types introduced later. Keep the clock domain unchanged.

```haskell
evidence <- PG.inspectActivation dsn currentBackend clock originalRelease required originalId
```

| Result | Meaning in this snapshot |
|---|---|
| `Right CurrentServing` | The recorded target is the current incarnation in serving mode. |
| `Right CurrentOffline` | The same incarnation has been stopped and no successor is recorded yet. |
| `Right ActivationSuperseded` | The binding is historical and a successor has replaced the recorded target. |
| `Right NotRecorded` | This exact source or a verified successor covering the original point lacks the requested ID. Confirm external custody before any retry. |
| `Left failure` | Unresolved. Preserve the request. An incompatible reader, unrelated copy or broken evidence cannot establish absence. |

The result carries no token. The reader replays the full current history, verifies projections and the administrative chain, and compares the exact independently supplied bytes and key to the recorded binding. An existing binding already contains the registry at its original cut. The current reader may have additional registrations. For an absent key at the source, full equality with the required source point is still necessary. Neither allocator readiness nor a current clock sample is required to inspect historical evidence.

Both status reads use one read-only repeatable-read transaction. A writer may stop or replace the target while a reader is running. The result describes the reader's snapshot. Use `checkActivation` to obtain a token only with the matching registry. This stricter operation also checks allocator capacity as of the observation, like ordinary open. `Active` is a committed binding, and `Replaced` includes a current target taken offline. A historical result never authorizes switching to a new key or reviving an old lifetime.

`verifyOffline` and a fresh `activate` sample the target clock against their independently audited floor. A failed sample before rotation leaves the authority offline. A repeated successful activation can return the prior token during a clock incident. `openActivated` checks the live clock again in its own audit. Existing historical outcome reads remain available. On a previously audited serving handle, `checkReady handle` checks the header, mode, incarnation, directory, allocator and live sample and returns the observed time. It does not rerun the entire audit. A successful probe reserves neither time nor future capacity. Keep checking each timed operation.

## Run allocator

PostgreSQL uses one database-wide run sequence. A modern transition takes `SHARE UPDATE EXCLUSIVE` on `authority` before locking the target row `FOR UPDATE`. Concurrent maintenance is serialized before either administrator can wait on the other’s target. Ordinary writers on sibling authorities can continue through the expensive audit. After the history, projections, chain and required point have been checked, the transaction upgrades to `EXCLUSIVE` and reads the global run maximum and nontransactional sequence state. The lock drains all conforming allocators and stays until the transaction ends. Expect a possible wait during that upgrade. Drain the target first, including delayed writers that could queue behind its row lock. Legacy adoption and schema migration keep their earlier broader exclusion.

The check requires the expected identity sequence, positive unit increment, minimum one, cache one and no cycling. The next candidate is `last_value + 1` if called, otherwise `last_value`. It must exceed the global maximum and fit below or at the sequence maximum. Gaps are valid. The check neither calls `nextval` nor resets the sequence. A reset, unsafe configuration or exhaustion blocks service. Keep the database isolated, investigate other consumers and recover a valid sequence state under database-wide administration. Drain any sessions holding old cached values. Recheck before activation. A readiness test cannot reserve capacity indefinitely.

## Grants and receiver evidence

A successor reconstructs a per-run fence ceiling from the acquisition receipts covered by the most recent activation. A fresh `Begin` using an older grant aborts with `Fenced` even if the caller recovered it through `Outcome` or `PriorLease`. No send occurs. The original acquisition receipt remains readable. Let its lease expire and acquire a fresh grant under the existing policy. A prior committed `Begin` remains historical. It can still represent real execution, and a delayed call may reach the receiver. Keep stable keys, idempotency, permanent refusals and reconciliation. This rule applies to PostgreSQL handovers.

## Historical grant checks

The replay pass records each successful acquisition and successful `Begin` once. The verifier then walks the validated activation chain in order. It splits this event stream at the per-lane positions of each cut. Through the following interval, a successful `Begin` must use a fence greater than the maximum acquired for that run at the cut. New acquisitions in the same interval contribute to the next boundary. This also covers repeated activations with no new receipts. Rejected requests and a later `Finish` for an earlier successful `Begin` remain valid. Legacy full-point activations predate this rule. Their historical sends retain legacy semantics, while outstanding old leases remain fenced on open.

## Reusing a local replay

The optional source plan binds the original handle and manifest. The opaque target permit binds its own configuration and an independent offline replay. Neither can serialize executable state. The earlier `restoreManifest` and `takeOffline` pair remains available. Discard both plans as soon as the transition is resolved.

| Stage | Required work |
|---|---|
| Capture | Full replay, projections, chain, allocator and manifest |
| Planned stop | Under exclusion compare the complete history with the source plan and check current projections, administrative records and allocator |
| Offline verification | Independent full replay on the target against externally retained evidence |
| Activation | Under exclusion compare the complete history with the target permit and recheck all current projections, administrative records and allocator |
| Pinned open | Full replay in the actual serving snapshot, including legitimate later activity |
| Retry on a successor or status lookup | Fresh replay and request-binding check |

An exact comparison covers authority, epoch, incarnation, clock domain and floor, all lane tips and every ordered receipt field and body. A difference stops the planned transition. Equality allows reuse of the pure workflow results and the lane index. The current SQL projections, ledger and allocator are still checked. No suffix is skipped on the strength of a cursor. The host must keep workflow definitions deterministic and the deployed program fixed throughout each plan.

Default retention is limited to 16,384 receipts and 16 MiB of combined operation keys and bodies per plan. Above either limit the corresponding stage performs full replay. To replace both input limits use `prepareStopWithBudget bytes source release` and `verifyOfflineWithBudget bytes targetDsn backend clock release required`. Both use the same estimate, the largest of 64 KiB, 6,144 bytes per receipt and 12 times the combined key and body size. Zero forces fresh replay. A reservation must fit the supplied limit and current process scratch capacity. Otherwise the transition can proceed with full replay, subject to normal audit admission. Decoded workflow state, indexes, fresh comparisons and concurrently held plans can use more heap. The first transition attempt atomically consumes the retained replay, including when that attempt fails. Full verification remains available on retry. Drop unused plans and close drained source handles. The plans expire with the process. Storage reads still grow with history length.

## Cost and limits

Capture, verification, activation, status resolution and pinned opening still inspect full history. The replay index keeps exact operation IDs for duplicate detection. Original response lookup continues to use the durable receipt. The verifier may materialize an index of all lane positions, and old activations retain their original full evidence. The compact manifest reduces repeated storage. It is not a replay checkpoint. The tests cover isolated PostgreSQL copies, real process interruption and deliberate omissions. The protocol assumes trusted SQL ownership, conforming writers, independent custody and external fencing. It provides no automatic failover, backup freshness oracle, external evidence service or history deletion.

## Cache policy and shadow comparisons

`openActivatedWithCache heapBytes dsn backend clock release token` performs the same lifetime, ledger, allocator and clock checks as `openActivated`. Set zero for a cache-free successor. Neither the [diagnostic open](SHADOW.md) nor a checkpoint pin can substitute for the required activation token. A new activation invalidates every earlier generation for suffix comparison even if no receipt changed.
