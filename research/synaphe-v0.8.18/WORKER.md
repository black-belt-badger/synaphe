# Driving Synaphe from a trusted host

The v0.8.13 independent reference adapter uses a separately operated effect-owner database. See [the release guide](README.md#independent-receiver-recovery) for provisioning, inquiry and supported recovery boundaries. The attached-file receiver below is retained as a local continuity control.


[Portable driver](src/Synaphe/Worker.hs) · [Runnable FX and AI example](examples/WorkerDemo.hs) · [Shared laws](src/Synaphe/Storage/Conformance.hs) · [Storage contract](BACKEND.md)

A workflow author still writes pure transitions. A host runs one or more bounded workers against a `Storage IO` port. The runtime is versioned together with the storage kernel. Hints, placement, leases, command receipts and permission to call a receiver are distinct.

## Host construction

The following example assumes a qualified `Synaphe.Worker` import as `W`. The host supplies the database port, durable request identity and journal, plus the receiver adapter. A single supervised poller may use `id` for its capacity bracket. A concurrent host should reserve a receiver slot before acquiring a lease, returning `W.NoCapacity` when saturated.

```haskell
let host = W.Host
      { W.continuity = checkReceiverHistory
      , W.port = store
      , W.authority = authorityId
      , W.epoch = currentEpoch
      , W.worker = Worker "Alice"
      , W.lease = Duration 2
      , W.freshId = allocatePersistentId
      , W.retain = saveBeforeSending . W.savedBytes
      , W.slotPolicy = const (pure W.DrainFirst)
      , W.withCapacity = tryReceiverSlot
      , W.deliver = sendToReceiver }
Right pump <- W.newPump host 64
slice <- W.runSlice pump (W.Budget 16 50000)
```

The numeric values are examples. Lease duration uses the authority clock. The slice limit uses monotonic host microseconds. The two notions of time must stay independent. The `Right` pattern above is shorthand. Production code must handle an invalid page size and all observation and write outcomes.

- **Allocate.** Generate a unique operation ID across workers and restarts. One ID binds one immutable request. The message key and external operation key may live much longer than a submission.
- **Retain.** Persist canonical bytes before each submission, including the actual `Begin` and the eventual `Finish grant transport`. Abort the call by throwing if retention fails. Use `W.retained host` for start, admission and receiver evidence submitted outside the loop. The raw port intentionally remains available to trusted integrations.
- **Supervise.** Nothing in this library starts a thread or silently retries a callback. Exceptions propagate. Retain the source envelope until its admission contract is met. After a worker dies, discard its volatile queue and rediscover. Preserve unresolved requests and receiver evidence independently.
- **Schedule.** One pump keeps at most one discovery page of up to 1,024 candidates. It coalesces duplicate run hints within a page, visits in discovery order and preserves remaining candidates across budget exhaustion. One slice advances by at most one page. The ordinary pump also peeks at one fresh candidate after visits to refresh the earliest wake. Empty pages with continuations are valid. Continue when a sweep is unfinished. On completion, wrap at the next poll. Poll on notifications and wakes and use a periodic fallback. Apply backoff to persistent faults and unresolved receiver checks. `sweepComplete` describes traversal, never global quiescence.
- **Bound work.** Budget checks happen between service attempts. Database waits, an in-progress attempt, synchronous callbacks and cleanup can overrun a slice. Configure adapter deadlines and receiver timeouts separately. Use bounded concurrency across workers to isolate slow callbacks. Give completion, reconciliation and admission independent capacity. Do not retain a queue lock or SQL transaction over receiver I/O.

Use `serviceOne host run` if you already have a broker, a routing preference or an urgent notification. A placement policy can prefer a warm worker and let another worker take over a delayed hint. Keep every fresh storage check. A delayed *offer* can commit after a later offer. Only durable admission assigns workflow time and order.

## Receiver continuity

Implement `checkReceiverHistory :: OperationKey -> IO W.Continuity`. Return `W.ReceiverCurrent key` only when an independent custodian or authoritative downstream reconciliation establishes the exact operation, current receiver and surviving decisions, including requests that might still arrive. Return `W.ReceiverUnverified` for missing, expired or temporarily unavailable evidence and `W.ReceiverLost` for known loss. Propagated I/O failures must leave the action on hold. The unconditional “current” callbacks in simple in-memory examples assume uninterrupted custody and are unsuitable for a restored receiver.

The worker checks before requesting a lease and again inside the fresh Begin callback. On `W.ReceiverHeld key`, stop automatic attempts and negative conclusions for that key. Persist the hold in the host or ensure the custodian continues to deny it after restart. A late hold leaves the actual Begin in the journal and issues no Finish. Resolve the saved intent, retain the obligation and seek authoritative evidence. Resume only after repair. A held key does not prevent independent work.

Use `W.withReceiver host key action` around reconciliation decisions including terminal refusal. `Nothing` means the action was withheld. Discovery, `Investigate`, `resolve` and the raw storage port give no permission to manufacture absence. A host observation cannot fence a delayed packet. The receiver must independently check its active identity and evidence in the same transaction as deduplication and the business effect or exclusion. Isolate other live copies. A provider whose action occurs outside this transaction needs an equivalent provider-specific contract.

## Independent reconciliation

```haskell
Right checks <- W.newReconciler store 64 250000
checkSlice <- W.runSlice checks (W.Budget 8 25000)
```

Run this pump on its own schedule, with independent inspection and proof-ingestion capacity. Give each pump one supervised owner for predictable rotation. It needs no `Host`, submits no commands, never acquires and cannot call `deliver`. The 250,000 microseconds are a local minimum interval between offers for the same attempt, measured at selection. They do not affect leases or database time. Zero disables the cooldown.

- An indexed hint can include both `Inbox` and `Reconcile`. Filtering a page can leave zero visits and a continuation. Keep advancing. Each candidate gets a fresh `NextCheck run afterLabel`. A stale hint may yield `Idle`.
- `Investigate x` asks the host to inspect the receiver using the original business operation key. Send validated evidence back as a keyed `Reply` through normal `Admit` and ordered publication. An empty lookup may race an outstanding call. Keep the obligation open or escalate. A read itself cannot settle anything.
- `CoolingDown x remainingMicros` suppresses another offer for that attempt. Continue to other labels. Arrange a local retry after the delay and keep periodic polling. The ordinary pump also rotates fallback `Investigate` results but does not rate-limit them. If both pumps run, use one policy for actual inspections, for example treating ordinary offers only as hints to wake the independent pump.
- With a stable finite set of N eligible labels on a visited run, N visits cover the set in label order with wraparound, including cooling labels. The next eligible visit after cooldown can offer the check again. Cursors and timestamps are disposable. The pump retires inactive runs after a missed sweep. Restarts, duplicate pumps, a moving candidate set and slow receivers preclude a wall-clock bound. A stateless `serviceOne` call alone has no rotation memory.

## When to sleep

Handle `scanFailure` and per-run errors first. Back off and retry failed reads. A failed post-service peek keeps completed results and clears the wake. Check `pollAgain` before sleeping. It requests a fresh bounded turn after a mutation, uncertain result, revisit or incomplete traversal. Even a complete sweep can create immediately runnable work. `nextWake` is a sampled authority time and covers scheduled transitions only. Use a periodic fallback and notifications for concurrent arrivals, plus separate cooldowns, capacity signals and error backoff. Never busy-loop a failed scan.

## What one visit does

| Recommendation | Driver action | What comes next |
|---|---|---|
| Mail or due timer | Read a fresh `NextPlan` and publish it. A changed winner may produce `Revisit` or `Published Stale`. | Rediscover after a bounded turn. A rejection still consumes its input. |
| Ready label | Submit `Local run revision (Claim label)`. | A claim creates an attempt. A later visit may acquire it. |
| Leaseable attempt | Reserve capacity, acquire, check the exact grant, then continue directly into `dispatchOnce`. | A newly confirmed matching `Begin` alone invokes the callback. A separate submission records the acknowledgement. |
| Wait, idle, completion or fault | Return `SleepUntil`, `Idle`, `Complete` or `NeedsInspection`. | Schedule a wake, rely on discovery, or escalate. |
| Check receiver | Return `Investigate attempt`. | Query the authoritative receiver and admit keyed evidence. Never convert an empty lookup into permission to repeat. |

The distinction between the last two stages of dispatch matters. A competitor should wait while a grant is live. The acquiring worker already holds the continuation. If it asks `NextWork` again and discards the grant, it can wait through every lease without calling the receiver.

`Dispatched` reports transport and the storage answer separately. `Unconfirmed` or `LostAuthority` can coexist with a real external mutation. `FinishAborted` includes the exact finish intent and a definite abort reason. Recover or reoffer that finish under its original binding. It must never cause another callback. `Denied` reports a committed gate decision. `Suspended` reports an adapter failure. Resolve a `Conflict` before submitting anything else against the disputed identity.

## Resolving an uncertain write

```haskell
case W.readSaved durableBytes of
  Left err -> quarantine err
  Right intent -> do
    observation <- W.resolve store intent
    case observation of
      Right (Found (W.PriorBegin (Right attempt))) -> investigate attempt
      Right (Found (W.PriorAdmission Deferred)) -> retryAdmissionWithNewId
      Right NotObserved -> keepOutstanding intent
      other -> handleEvidence other
```

This is a read-only operation. `W.resolve` reconstructs the result type from the stored command. It never submits or calls a receiver. `PriorBegin` gives the affected attempt, with no executable dispatch object. A newly acquired grant may be used only by the live, checked driver continuation. `W.withRequest` is the lower-level trusted escape hatch to query or reoffer an identical typed command. Preserve the exact IDs and arguments through an uncertain commit. Never reoffer an uncertain `Begin` as an instruction to send. A fresh result from an explicit resubmission could itself establish possible execution.

The intent envelope has a separate magic tag and version. Keep the journal trusted, bounded and protected. This codec checks canonical bytes, including trailing data. It does not authenticate the producer. Applications own journal durability, redelivery, cleanup and receiver evidence. The demo uses an in-memory journal to model a storage restart. The two-process regression also reads a saved intent from a replacement process. No file-based production journal is bundled.

## Recovering an outbound packet

The [reference adapter](recovery/receivers/Receiver.hs) illustrates the host contract for a lost reply. In addition to a canonical saved request, retain the exact operation key, attempt, grant, label and packet before handing bytes to the transport. Keep a separately recoverable witness of the transport row and its sequence. The example uses an attached SQLite file in a local transaction and excludes that file from selective restores. This models custody on a single machine. It cannot detect coordinated loss or rollback of all copies.

1. Find the business run, its current work and the most recent successful `Begin` for that operation. Verify the authority, epoch, ID, attempt, grant and committed body. An unresolved send must still match the active exposure. If a reply is already admitted or the run has completed, bind its exact bytes to the provider decision. A historical exposure supplies no new sending authority.
2. Before another acquisition or reconciliation, require one matching packet in both host and witness stores, including the original sequence. Check both directions of the full transport ledger. A missing row, duplicate or mismatch leaves the obligation unresolved. If custody is available the adapter persists the hold independently. Unavailable custody itself blocks progress. The test fixture isolates one business run per database and holds that entire fixture.
3. Enforce continuity inside the receiver mutation transaction, including for a delayed arrival. Recheck before accepting terminal evidence. A caller seeing a hold must keep the original intent and defer action. An absent provider record does not prove execution was excluded.
4. Only explicit repair may fill a missing host row from a unique, matching independent witness. Resolve conflicts separately. Release a hold only after validating the complete ledger and binding again. Repair performs no delivery or workflow submission. Resume through the ordinary driver. FX may repeat under its stable key. The AI tool requires a terminal decision under `NoRepeat`. A committed refusal must also bind later arrivals.

A replacement first checks the provider log, witness and host records. In this single-writer fixture only the final saved request may still be unobserved. For `Acquire` the current driver must request the very same command, with the original ID and exact bytes. A pending `Admit`, `Finish` or `Publish` may be resubmitted under that exact saved binding. Never execute a recovered `Begin`. Unresolved evidence remains outstanding. A committed Begin without a witnessed packet stays held for independent reconciliation.

After any transition reread current work. Process a pending reply without another transport call. On completion check the typed result, obligations, provider decision and amount or publication count. Return that result again after a lost response, without another lease, clock advance or workflow receipt. A conflicting provider history remains a reason to block even when the workflow has completed.

The fixture stores the provider origin and ordered decisions in `provider.sqlite`, outside the tested receiver and witness rollback. Every provider action and its record commit in one attached rollback-journal transaction. [Joint restore tests](review/evidence/restore.log) include delayed copies, a missing provider and eventual restoration of the matching records. Real systems need a provider-controlled atomic mutation and key-bound completion or exclusion record. All fixture files are local. Losing every current copy remains unrecoverable from the workflow alone.

See [the packet regressions](recovery/receivers/outbound.py) and [restart and handover controls](recovery/receivers/run.py). Production receivers must atomically maintain their own decisions and continuity checks. The host cannot reconstruct lost provider truth from a checkpoint.

### Receiver reconciliation in v0.8.12

A provider invocation appends an ordered decision and a matching post-state in the same commit as the simulated effect. The provider also retains a separate first result per operation with its immutable body and business state. Reserve reads current status. Order, booking and publication decisions are final. A repeat can advance the call counter while preserving the original answer and economic state. Settlement and delayed publication share the same operation.

Matching local projections alone are insufficient. Compare both against the latest provider state and verify continuity, final bindings and transport custody. With a complete ledger and no unresolved transport hold, `Receiver reconcile` can copy the latest provider projection to both local stores. It checks the repaired state before commit and emits success only after commit. This command never submits a workflow request. Missing or conflicting history requires independent evidence.

An acquired replacement FX lease is distinct from an exposed attempt. Until expiry, wait. Under exclusive restart, an exact saved Begin which remains unobserved, matches the expired replacement grant and has no corresponding transport row can be archived in both journals. Obtain a fresh lease through ordinary work. Never issue the archived Begin. A committed Begin without its own packet remains held. This case is specific to the repeatable booking and never permits a new AI tool send.

The test host durably records the original manifest and request in `handover.sqlite` before stopping the source. It resolves that activation on every retry. A confirmed successor is reopened directly. An unseen request requires the original point to verify before activation. A stale or unresolved plan must stay stopped. The fixture models one isolated transition per installation and requires its control file to survive separately.

## Busy inboxes and cancellation

Drain-first is the default in the examples. A busy run can process every offered turn while a ready effect waits indefinitely or expires. `OfferSlot intake duration afterLabel` opts into the order change using `ReserveDispatch`. `Reservable run afterLabel` selects one ready, pending-dispatch or eligible same-key recovery label, wrapping lexicographically. A live slot suppresses fresh recommendations. Hosts can use the last selected label as the next cursor and enable the policy after a bounded burst. A reservation is advisory until committed. When a cut succeeds, the worker immediately attempts the winning publication so that repeated expiry alone cannot consume every visit.

`KeepOpen` lasts one logical tick. Mail through the cut stays ahead. A subsequent cancellation can lose to dispatch. `PauseFresh` can defer new inputs. During a same-key recovery cut a new reply for an exposed effect retires the cut and joins the FIFO. An existing grant must pass `Begin` again and cannot jump that reply. A repeat cut ends by its send deadline. It cannot authorize a `NoRepeat` send. The original `Reserve` keeps its original candidate set and operation encoding so old negative receipts remain valid. A committed `Deferred` is permanently tied to the old request. Preserve the same envelope and use a new OpId for a later admission only once the old result is known. A committed timer tie and all order checks remain in the kernel.

There is no global fairness guarantee under overload, a permanently busy mailbox with drain-first policy, a nonadvancing clock or an unavailable receiver. The reference pump has no membership service or permanent process owner. It tolerates duplicate scheduling and relies on durable rediscovery for missing hints.
