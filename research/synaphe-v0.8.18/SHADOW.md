# Optional durable checkpoints in shadow mode

**Disabled by default.** Normal initialize, open, submission, handover and worker paths never read this store. A candidate can yield only a pin or comparison result. Even the combined open returns a handle derived solely from full replay. No API accepts a shadow payload as a serving lifetime, permission to deliver an effect, or reason to delete history.

## Independent prefix verification in v0.8.12

The [new path](postgresql/src/Synaphe/Storage/PostgreSQL/Independent.hs) returns only `Either Failure ShadowPin` on capture or `Either Failure PrefixResult` on comparison. The source and destination arguments are libpq connection strings. Use the same [typed registrations](multi/Codecs.hs) for the diagnostic and the host backend. Existing workflow authors supply no new callbacks. The administrator supplies faithful inverses and equality for the participating types.

```haskell
let registration = Registration spec (Inverse readState readAction readError readResult)
    request = PrefixRequest owner epoch (Deployment build) bundle
                            [registration] Original Nothing
    backend = registeredBackend request
Right () <- installShadow destination
Right pin <- capturePrefix source clock request destination
-- Retain pinBytes pin independently. Later, recover the exact pin with readPin.
result <- comparePrefix source clock request destination pin
```

`Original` requires an installation with no activation. After rotation construct the request with `Activated token` using the externally required serving lifetime. Retain the exact source manifest and activation request outside the restored installation. Require `Just terminalManifest` in place of `Nothing` to demand equality with an independently retained **terminal** cut. A prefix may precede that terminal cut. Renew the terminal evidence for a new drained cut. A lifetime alone cannot distinguish every sibling. Even on a miss, the full audit must satisfy the exact target and any mandatory terminal evidence.

1. Drain writes before capture. Bind the real executable, configuration and registered formats to an immutable deployment and version the codec bundle. Both identifiers must contain 1–1,024 bytes. Capture uses the complete ordinary audit and [checks actual typed values](src/Synaphe/Storage/Snapshot.hs) before accepting the canonical reconstruction. Duplicate formats and legacy lineage are ineligible. Publication uses a distinct v2 tag and the [same immutable storage](postgresql/src/Synaphe/Storage/PostgreSQL/Generation.hs) as v1. Keep the 32-byte pin outside the store. A retry on the same cut is idempotent.
2. In one source snapshot sample the clock once, check the allocator and run the candidate first. Verify every current receipt byte with the per-lane rolling commitments. Check the exact saved tips, operation order including no-run replies, all activation boundaries and the first uncovered positions. No covered row may follow a suffix row. A growth-free change of time is a miss. See the lane rules below.
3. Rebuild the saved machines, then consume suffix records incrementally from the ordered cursor. Check record metadata, grants, ownership, work, schedule and directory projections. In an activated lifetime also decode covered grant events and check frozen intervals against lineage. At depth zero use the verified capture's grant baseline. Compare it with the complete replay's final grant map before reporting agreement.
4. Run ordinary verification in that same snapshot regardless of an optional miss. The candidate cannot seed it. Compare the frozen and acquired ceilings, typed round trips, complete canonical machines, current work and decisions at the floor and shared sample. Continue to require `openActivated` for a pinned service and independent receiver continuity before external effects.

| Diagnostic result | Meaning |
|---|---|
| `Right (PrefixAgrees runs covered suffix)` | Both checks completed and agreed at this cut. The counts include no-run rows. |
| `Right (PrefixMiss reason)` | Candidate unavailable or rejected. The ordinary audit and required evidence passed. |
| `Right (PrefixDisagrees reason)` | The two completed paths failed the final comparison. Investigate and keep reuse disabled. |
| `Left failure` | Mandatory verification, scope, readiness evidence or admission failed. Establish the cause before serving. |

## Inert cache reconstruction

The optional host API preserves `comparePrefix` and adds a detailed report. For example, compare a 256 MiB cache allowance with at most 4,096 new receipts. These are illustrative inputs. Ordinary service uses neither value.

```haskell
report <- inspectPrefix (256 * 1024 * 1024) (Just 4096)
                        source clock request destination pin
```

`Nothing` leaves the tail length unlimited. The simple comparison uses the normal 1 GiB handle budget and no suffix cutoff. Both paths sample currently available process cache capacity and compare against a real, independent priming pass with those same limits. No process cache bytes are reserved or installed by the plan. A concurrent change can alter what a subsequent open admits.

The [independent cursor](postgresql/src/Synaphe/Storage/PostgreSQL/Independent.hs) accounts for each run's exact step and body length, ignoring no-run operations only for cache weight. Those operations still participate in ordering, membership and journal verification. The [shared cache policy](postgresql/src/Synaphe/Storage/PostgreSQL/Cache.hs) ranks complete heads by descending weight with deterministic run order for ties. It applies the normal step floor, count, byte, base and eviction rules to inert images. The second pass obtains its own primed cache from verified transitions. The two sides compare selected runs, steps, ages, weights, charges and available images. The full machine, operation sets, projections, grants and current decisions must agree separately. All these structures are discarded before returning the strict diagnostic.

* `PrefixReport (PrefixAgrees ...) Nothing (Just (CacheMatched count encoded estimated))` means all selected entries matched at this snapshot. Both sizes are bytes. A disabled cache matches zero entries.
* `CacheNeedsReplay missing` means ordinary priming selected an earlier, partially fitting base. Only the current image was available from the shadow fold. The matching metadata cannot supply that older machine. Never substitute its newer head.
* A miss or disagreement supplies a stage and no preview. An absent destination row fails at `Destination`. Clock-only growth and an excessive suffix are declined at `Eligibility` before decoding machines or visiting the journal cursor. The initial sizing query and generation read still cost time. The mandatory audit always runs before reporting a miss. `Left` carries a failure of the overall diagnostic, including insufficient capacity to run the audit.
* A suffix transition rejected at `Suffix`, a final semantic disagreement at `Comparison` or cache drift at `CacheComparison` merits investigation. Quarantine the affected deployment and registration for reuse. A verified machine today does not establish equivalence under all future inputs. The [signed-zero tests](prefix/evidence/probe.log) deliberately demonstrate a violation of the host's fidelity assumption.

## Memory and scheduling

The [reader](postgresql/src/Synaphe/Storage/PostgreSQL/Generation.hs) uses a repeatable-read destination transaction. It first obtains the stored length. It declines values above 64 MiB or whose length times 16 exceeds the candidate allowance. The multiplier is a conservative admission estimate for transfer, decoding and comparison. It is not a bound on the heap. A bounded preview reads the existing three-field header in increments of 1, 4, 16 and 64 KiB. For small values a prefix can contain the entire value. The preview has no authority to accept data. Accepted reads must still match the exact retained pin, the previewed fields and canonical encoding. Each top-level collection is capped at 65,536 entries.

For v2 the preview checks deployment, scope, codec, clock, lane boundaries and suffix eligibility. If the source already exceeds 65,536 plus the requested suffix allowance, the diagnostic skips destination access. A miss still requires a successful full audit and all requested activation and terminal checks.

Use `configureRecoveryWithReserve scratch resident foreground` to protect a specific concurrent foreground requirement. The configured floor must be nonnegative and no greater than scratch. At admission, an optional operation must leave at least `max(1 MiB, foreground)` free after accounting for existing use. Queued work uses the bulk semaphore. This rule cannot promise a latency deadline or reserve capacity against other foreground operations.


A single process admits at most one standalone shadow operation at once. It queues before taking a bulk slot or connection. The second bulk slot is available for ordinary work. An atomic scratch reservation leaves at least half the configured pool and at least 1 MiB outside the diagnostic. Ordinary work may already occupy that room. Configure host-level capacity separately across processes and impose deadlines for slow stores.

Let `W` be the larger of 12,288 bytes per current receipt and 24 times combined operation and body bytes. A paired v2 check charges twice `max(64 KiB, W)` through final comparison on a hit. On a confirmed miss the extra share is released after closing the candidate savepoint, before the ordinary audit. If only one such estimate fits it runs just the mandatory audit and reports `PrefixMiss Contended`. If even that cannot fit it returns `Left Contended`. The [tests](prefix/Probe.hs) check contention, queued cancellation and release at four capture boundaries.

Capture holds a single charge of `max(64 KiB, W + floor(W/2))` from before the fold through destination commit. The v2 audit keeps rolling lane commitments, activation cuts and successors. It rereads ordered operation IDs in the same source snapshot. Binary insert parameters avoid a complete SQL text encoding. A shared lock, exact length and ordered 1 MiB slices verify all stored bytes including the last remainder before a confirmed commit. An uncertain reply permits an identical retry at the same cut. A conflicting row is never overwritten. The 65,536 receipt and 64 MiB generation limits remain. The outer encoder stops after the limit plus one byte. Neither limit bounds process memory. [Measurements](MEASUREMENTS.md) exclude the server.

## Original v1 host protocol

Use the [PostgreSQL shadow module](postgresql/src/Synaphe/Storage/PostgreSQL/Shadow.hs) from a trusted administrator. Register one [host codec](multi/Codecs.hs) per participating format. The existing `Spec` supplies the workflow and encoders. The host supplies inverse decoders for state, actions, errors and results. Pin the deployment to the actual build, configuration and registry, and version the codec bundle. Keep the primary and receiver evidence independently recoverable.

1. Provision the optional destination once with `installShadow destination`. It creates `synaphe_shadow.generation`. A separate PostgreSQL database works. Protect the store like the journal because the decoded business history may be sensitive.
2. Drain the authority, keep the deployment fixed and use a fully verified serving handle. Call `captureShadow db destination release codecId codecs`. It reads the lane directory in a consistent snapshot. If the operation count fits, it runs full verification, checks the clock and allocator, and derives the candidate. A concurrent change can make the pin stale immediately. The API does not enforce operator quiescence.
3. Capture rebinds and compares the candidate before writing. It requires fsync and synchronous commit on the destination. One transaction inserts a complete payload keyed by its SHA-256 digest, reads back the bytes and commits. An identical retry is idempotent. A rejected transaction cannot replace the last known generation. Resolve an uncertain response by retaining the previous pin and repeating capture at the unchanged cut.
4. Preserve `pinBytes pin` (32 bytes) outside the database together with the intended deployment and codec identity. Load it with `readPin`. The digest identifies bytes. It cannot establish independent custody or freshness by itself. Never ask the restored database which pin to trust.
5. Call `compareShadow db destination release codecId codecs pin`. The authoritative snapshot is checked **first**, even for a missing generation. Compare at the exact same cut, including clock floor, deployment and incarnation. Keep normal verification and recovery enabled in every case.

6. For a newer journal in the same lifetime, `compareShadowSuffix` takes the same arguments. It first attempts exact agreement. For an ordinary unpinned cold open, `reopenCompared dsn backend clock destination release codecId codecs pin` shares the audit and returns `Either Failure (PostgreSQL, ShadowResult)`. It uses the default cache. Close the returned handle after draining it. Continue to use `openActivated` or `openActivatedWithCache` when the target lifetime is required.

| Result | Operator response |
|---|---|
| `Right (Agrees runs bytes)` | Record agreement for this cut and these codecs. Continue with the ordinary verified handle. |
| `Right (SuffixAgrees runs covered tailCount)` | The candidate replayed exactly that many suffix receipts after a verified cut. The counts include no-run receipts. |
| `Right (ReplayOnly reason)` | Disregard the candidate. Investigate stale, missing, damaged or incompatible generations. |
| `Left failure` | The authoritative check or experiment admission failed. Establish readiness independently through normal recovery. Shadow state cannot clear the failure. |

## What is compared

The versioned payload binds the full restore manifest, frozen and acquired grant ceilings, ordered operation IDs including negatives without a run, and canonical per-run state. Each run includes its step and seen operations, image, history, inbox, typed status, original start, time, revisions, installed effects and phases including retired labels, and timer activations. Historical responses remain in the journal. [Typed reconstruction](src/Synaphe/Storage/Snapshot.hs) rebuilds the entry and mailbox indexes, re-encodes the result, and compares current work plus the next proposal and resolution against ordinary replay at the durable floor and at one shared clock sample. The [backend](src/Synaphe/Storage/Backend.hs) returns no reconstructed machine to the caller. Checking the next decision cannot prove equivalence of arbitrary future programs. Keep deployment pinning mandatory.

## What makes a v1 suffix eligible

[The verifier](postgresql/src/Synaphe/Storage/PostgreSQL/Shadow.hs) always checks the authority first. It reads a complete, validated lane index and the canonical stream from that same snapshot. The external pin binds one generation, including the saved manifest. Agreement requires all of the following.

1. Scope, source incarnation, clock domain, lane count, deployment, format registry, activation depth and chain agree. The floor may only advance. A change of time alone is stale. Each lane appears once in order, including empty lanes. Its saved position, height, timestamp and rolling digest must equal the corresponding verified entry.
2. On each lane that grew, the first uncovered position must exist. Its height must strictly exceed **every** covered height and its time must be at least the saved floor. Per-lane heights strictly increase and ticks never decrease. Thus every later row follows the entire cut in canonical `(tick, height, lane, position)` order. A scalar maximum or current tips alone can miss a late commit. This sufficient condition deliberately rejects some harmless interleavings.
3. Split by the saved vector. Require exactly the covered count, no later covered row, exact ordered operation IDs and identical prior and acquired grant ceilings. Replay the grant interval against the frozen ceiling. An activation invalidates a pin even when all receipt bytes are identical.
4. Independently decode the saved machines. Rebuild business ownership, message ownership, run indices and the global operation set. Resolve a message against its current owner at each step. Apply the ordinary typed record verifier using only the candidate's prior facts, including no-run replies and new starts. Check every resulting head, operation set, canonical machine, schedule and next decision against the ordinary audit. This computation has no SQL mutation, delivery or cache-install path.

The [barrier controls](audit/lanes/evidence.log) cover 2, 4 and 8 lanes, both tied and earlier clocks, later tips masking earlier gaps, changed activation, and reordered commits *within* a valid suffix. The [clock controls](audit/checkpoint/evidence/scope.log) check a due timer where identical format tags hide different code. These are finite checks. The host still owns deployment identity, quiescence, receiver custody and fencing.

## V1 cost and limits

Capture rejects more than 65,536 operations from the directory before reading the journal. This early refusal conveys no readiness information. A generation may contain at most 64 MiB after encoding. Capture encodes each candidate once, then decodes and checks that representation. Comparison verifies the entire accepted generation and audits the full authority even on fallback. Only the captured prefix is capped at 65,536 rows. A suffix can extend past that count.

Standalone v1 capture and comparison share the protected slot. Capture uses the capture-sized charge. Comparison reserves the audit weight plus a separate candidate allowance of the greater of 128 KiB and the audit weight. The larger minimum accommodates small histories containing several machines. The v1 audit still needs the complete history and lane index. In the combined `reopenCompared` path the real open is authoritative and its optional comparison can report `ReplayOnly Contended`. The ordinary open retains its charge through clock sampling, the optional comparison, snapshot commit and the cache admission decision. That combined path still holds the snapshot during destination I/O. Use host deadlines and exclude it from latency-critical paths. Stored generations accumulate until removed by the host.

[Historical v0.8.9 measurements](audit/TABLES.md) compare normal open, a separate exact comparison, a combined exact open, a missing pin and a two-receipt suffix. The [mixed test](multi/evidence/business.log) used two databases on one local cluster with separately retained test pins. A receiver can change independently while all journal bytes and the pin remain identical. Keep every original receipt and independent receiver witness. Before considering promotion, establish a durable way to validate the prefix and current projections without full replay, exercise interruption and independent restoration, and demonstrate a net recovery benefit under the intended load.
