# Synaphe 0.7.1 · SQLite recovery and indexed work

**[What changed, measurements and regression tests](V071.md)** · [SQLite API and recovery procedure](sqlite/README.md) · [Crash experiments](CRASHES.md) · [Shared storage contract](BACKEND.md)

Submission prepares verified run prefixes before acquiring the writer. Discovery reads an indexed schedule. A separate continuity database lets both existing and replacement handles detect incomplete storage. The FX and AI workflows and the public workflow language are unchanged. Use new schema 2 files for this lab. Keep the 0.7 environment for schema 1 data.

After caching dependencies with `cabal build all --enable-tests`, run `bash verify.sh` from the complete lab. Use `bash sqlite-lab/bench.sh` to repeat the optional performance measurements. The [test log](evidence/cabal.log) includes the three Cabal suites.

## Earlier examples on the compatibility runtime

The remaining sections describe the original IO registry exercises. Use Storage.Memory for the new archive and recovery API.

## Synaphe 0.5.1 · Progress under continuous arrivals

**[Start with the busy inbox walkthrough](BUSY.md)** or [run the Quint experiment first](../synaphe-quint/Busy.md). Compare [the dispatch schedules](examples/BusyDemo.hs), [two-worker tests](test/BusySpec.hs) and [host API](src/Synaphe/Runtime.hs). The workflow definitions remain unchanged.

## Earlier lesson · Messages, deadlines and commit recovery

**[Original v0.5 inbox walkthrough](INBOX.md).** The editor approves at tick 4 and the worker wakes at 6. The bookshop loses a commit reply and learns later that the purchase has already completed. Both recover the original decision through the host.

[Host API](src/Synaphe/Runtime.hs) · [Atomic operations](src/Synaphe/Runtime/Internal.hs) · [Both demos](examples/InboxDemo.hs) · [Inbox tests](test/InboxSpec.hs) · [Quint models](../synaphe-quint/V05.md)

Run `bash check.sh > run.log && python3 compare.py run.log`. Read the first AI and FX schedules in `run.log`. Recovery assumes a surviving in-memory registry. There is no disk backend.

## Retry, detachment and human approval

**Start with [the two policy choices and approval walkthrough](POLICIES.md).** The bookshop can repeat an inquiry and later detach it when a fill arrives. The AI workflow can stop waiting for a notification without permitting a repeat. Approval opens a separate, bounded window for execution at the publisher.

[Public API](src/Synaphe.hs) · [Policy checks](test/PolicySpec.hs) · [Approval tests](test/ApprovalSpec.hs) · [Six schedules](examples/ApprovalDemo.hs)

## Completion, receipts and exclusive ownership

**Read [the completion contract and migration notes](COMPLETION.md).** Plain completion now rejects outstanding MustResolve requests even before claim. Explicit cleanup and committing a result happen together. Each saved turn returns its revision and disposition. The [bookshop](IDENTITY.md) also enforces one owner per order.

[Completion tests](test/CompletionSpec.hs) · [Ownership tests](test/StartSpec.hs) · [Run the suite](#run-it)

## When can we still cancel?

**Start with [the Quint cancellation race](../synaphe-quint/Cancellation.md) and [the lifecycle contract](LIFECYCLE.md).** Run the same four schedules against a bookshop order and an approved publication in [Cancellation.hs](examples/Cancellation.hs). A claim reserves work. A lease lets the worker try to start. The first accepted dispatch records possible execution and invalidates older cancellation proposals. Only the application can confirm an outcome.

[Concurrency and replay tests](test/CancellationSpec.hs) · [Pure interpreter](INTERPRETER.md) · [Host protocol](#the-host-protocol)

## Starting a workflow

See [the business identity contract](IDENTITY.md). [StartDemo](examples/StartDemo.hs) reproduces two bank fills for one invoice and duplicate AI work. [StartSpec](test/StartSpec.hs) races concurrent starts and claims. Use one shared registry per application scope.

```haskell
purchases <- newRegistryWithOwnership "bookshop/purchases" P.purchaseKey P.orderKeys P.purchase
approvals <- newRegistry "editor/publications" A.publicationKey A.workflow
result <- startOrLoad approvals 0 (A.Publication 42 1 "draft-7")
```

An identical retry loads the original live store. A changed input under the same business key yields StartConflict. The registry lasts only as long as this host. Allocating a second registry under the same name creates an independent authority.

This local Haskell candidate follows the [Quint refusal race](../synaphe-quint/Refusal.md). The example publisher owns the decision to publish or permanently refuse one operation. The workflow consumes evidence and the host enforces lease ownership. All state is in memory. Nothing is sent to a live service.

## Follow one approval

1. [Approval](examples/Approval.hs) opens the decision listener and queues the optional notification together. The owner’s decision is a signal. A matching approval issues a time-limited [authorization](examples/Authorization/Internal.hs) for the exact proposal. A tool timeout opens an investigation. Each NoRecordYet keeps the tool unresolved and installs the next one-shot listener. An owner cannot settle the workflow with a Boolean. A matching final receipt settles Done or ExecutionExcluded. The same receipt arriving through the other channel becomes a duplicate.
2. [Publisher](examples/Publisher/Internal.hs) uses the pair of application publication ID and immutable revision as its operation key within a single receiver. Reuse with changed tool or arguments is a conflict. A new revision is a distinct operation requiring independent approval. The first terminal result sticks. For a first arrival at or beyond the authorization cutoff, the publisher records a permanent refusal. Both publish and refuseOrReport return that result on repeated calls. A read cannot create a refusal.
3. [Refusal](examples/Refusal.hs) pauses Alice inside dispatch and advances the host past the timeout. The sender can lose bookkeeping authority while the publisher still returns useful evidence. The two receiver commands update the same IORef atomically. The increment of a mock counter is the entire simulated external mutation.
4. [Tests](test/RuntimeSpec.hs) cover both winners, looked-up absence, lost replies, payload conflict and separate revisions. The pure tests check wrong reviewer, different proof, repeat observation, late duplicate, contradictory evidence and replay. A negative fixture checks the private proof constructor.

| Haskell schedule | Quint run | Final result | Publications |
|---|---|---|---:|
| ObserveFirst | refusalObserveTest | Done | 1 |
| RefuseFirst | refusalFirstTest | ExecutionExcluded | 0 |
| PublishFirst | refusalPublishFirstTest | Done | 1 |
| LostRefusal | refusalLostTest | ExecutionExcluded | 0 |
| LostPublication | refusalLostReceiptTest | Done | 1 |

The schedules compare outcomes. Haskell performs an extra publication request to check that the existing outcome is returned. Its logical timeout can also precede publication in the lost-receipt case. This is a correspondence check on selected observations, not an equivalence proof.

### What the application must supply

An opaque Proof prevents accidental construction in client code. Any test can run the pure mock against a separate empty ledger. A production adapter must authenticate the authoritative receiver and verify operation namespace, payload and source. An owner role alone is insufficient. A transport-level ReceiverRefused, expired lease, absent record or failed callback is not a permanent exclusion. Unless the publisher can atomically prevent future execution, the workflow must keep negative lookups unresolved. Never put a database marker in front of an independent publication call and assume they are atomic.

### Catch up after a missed deadline

The reference host exposes `observedAt view` for current store time and `now (inspect view)` for the last accepted logical turn. After advancing the clock, use `driveOne store` or `driveUntil store budget trigger`. A timer wins an exact tie. A message admitted strictly earlier keeps its original time and position. Use `readMessage` or `readTimer` to observe evidence without consuming work. Starting a new callback uses current store time.

With no timely decision the AI example expires at logical 5 when the host wakes at 6. The FX example wakes at 8 and queues release at logical 7 for an order that never started, including one with an unused lease. A started order retains its hold. A timer at 2 that adds a three-tick timer reaches 5 even when waking at 10. A dispatched model request with no reply ends in ModelUnavailable after ten ticks, an example-specific policy. The tool response clock starts at BeginDispatch.

### Scope

The FX domain remains independent. Approval uses definition version 8, purchase and quotes use version 5. Histories record BeginDispatch and each committed disposition. Use the original interpreter or migrate older histories explicitly. The inbox can accumulate observations while workers are down. History alone does not reconstruct the registry.

## Run it

With GHC 9.10.3, base, binary and bytestring, run `bash check.sh`. This compiles the library, tests and demos with warnings as errors, runs the scenarios and checks ten invalid clients. Run `python3 compare.py` to cross-check two busy-inbox schedules, four deadline schedules, four recovery schedules, four cancellation schedules and five refusal schedules against the saved Quint traces. Alternatively run `cabal test --offline` and `cabal run synaphe-demo --offline`. The compile-failure fixtures are specific to the shell script. [package.yaml](package.yaml) is the source for Hpack.

For the previous lease exercise, start with [the eight receiver runs](examples/Zombie.hs), [the runtime](src/Synaphe/Runtime.hs) and [the regressions](test/RuntimeSpec.hs). The [interpreter guide](INTERPRETER.md) describes the inherited pure API and examples. See [the v0.2 assessment](V02-BASELINE.md) for what motivated this experiment.

## The host protocol

The trusted host obtains a store from startOrLoad. Use openIsolated only for independent simulations. A view is an immutable observation bound to its source. `inspect` exposes the workflow state and `outbox` lists the attempt and transport status of each current row. Payloads visible to trusted inspection code are data. Only a lease is accepted by the runtime's dispatch operation.

```haskell
-- Illustration of the success path. The demo also exercises losing paths.
view <- readView store
Right candidate <- pure (propose view (Claim effect))
Saved (Receipt _ Continuing (Just attempt)) <- commit candidate
Right grant <- acquire store (Worker "Alice") attempt 5
outcome <- dispatch grant adapter
```

1. **Propose.** Use `propose` for a local control. Use `admit` for external input and `nextTurn` for the earliest pending message or due timer. A successful proposal closes over the exact store, expected revision, clock, candidate session and any pending attempt. Its constructor is private.
2. **Commit.** Recheck the workflow revision and the winning trigger atomically. See [the control and reserved-claim rules](BUSY.md). `Skipped` records a rejected input. `Reload` means re-read and decide again. A successful commit saves the session and any job in one operation. Each Saved receipt distinguishes Continuing, Completed and DefinitionFault. The update uses the latest relay state for surviving jobs. It retires jobs when the attempt is superseded, resolved, detached or timed out.
3. **Acquire.** A positive duration grants an exclusive lease on a current attempt. Each grant advances a store-wide generation. A fresh worker can take over an expired, unused lease. Acquisition never changes the logical workflow revision. `tick` is the authoritative absolute test clock. It cannot move backwards.
4. **Dispatch.** The first start of an attempt records BeginDispatch and increments the workflow revision in the same update that moves the lease to Sending. An eligible transport takeover preserves the existing start and deadline. A reused lease, elapsed deadline, changed attempt or lost grant returns `NotStarted` without invoking the callback. The callback receives the original effect key, attempt, payload and new fence. It runs outside the transaction. It can stall, fail, or outlive the lease.
5. **Record.** A second atomic update checks the attempt, owner, token, expiration and Sending state. A successful transport acknowledgement marks the job Delivered. A stale completion yields `LostAuthority ack`, preserving what the adapter reported. Unknown or refused responses remain unconfirmed. Adapter exceptions propagate with Sending preserved. The workflow consumes authenticated business evidence separately through `admit` with `ReplyTo` or `SignalTo`. A transport receipt by itself cannot complete the business workflow.

The reply clock starts at the first accepted dispatch of each attempt. A due timer or earlier pending message blocks fresh sends. A live dispatch opportunity can order later mail behind that start. The runtime checks the original send-by deadline and response deadline before starting I/O. It cannot retract a request or enforce a deadline once the callback has begun. An adapter with a strict business cutoff needs receiver-side enforcement.

## Incoming and outgoing identities

| Identity | Changes when | Used for |
| --- | --- | --- |
| `MessageKey` | A source submits a distinct observation | Find the original binding and resolution across a registry |
| `EffectId` | A new logical effect is created | Stable receiver deduplication key for one immutable intent |
| `Attempt` | The workflow explicitly accepts an allowed Retry | Attempt-specific timer and history |
| `Fence` | The store grants dispatch authority, including takeover | Ordering within the protected resource and rejecting stale completions |

A transport takeover preserves the effect and attempt. An explicit workflow retry changes the attempt and retains the effect key. A real adapter needs an injective key in the receiver's namespace, bound to the exact immutable payload. A bank may require its own order identifier. The demo's fences are comparable only inside one authoritative run. A resource shared across runs requires one durable generation source for that resource, including failover and restore. Never compare unrelated counters.

## Decisions supported by the model

- A worker can lose its lease after checking and before sending. Persistence rejects its stale completion. It cannot undo external I/O.
- A receiver that has observed 42 can reject 41. When 41 arrives first, both 41 and 42 can pass a monotone fence. A stable key prevents the second application of this one intent in either order. The receiver must perform the check, mutation and receipt update atomically.
- An unseen newer grant cannot be inferred from a local maximum. Strict current-owner enforcement needs coordination at the operation's decision point. A separate remote validity check followed by a write leaves another gap.
- Before BeginDispatch an unused grant can be replaced safely. After BeginDispatch, only `SameOperationKey` allows transport takeover in this candidate. An ambiguous `NoRepeat` send returns `NeedsReview` on otherwise eligible takeover. Once the response window closes, use the workflow timer and its evidence path. Expiry alone is never proof of non-execution.
- The demo intentionally passes an idempotent intent to inadequate receivers to reproduce the counterexamples. Choosing `SameOperationKey` is a host promise that must be justified by the real adapter. The type checker cannot verify a remote service.

## Evidence and limits

[RuntimeSpec](test/RuntimeSpec.hs) exercises the real bookshop reservation and send-by window, a tool approval with a callback exception, two proposals, same-worker reacquisition, late evidence, workflow Retry and an eight-case receiver matrix. [SendProposal](test/negative/SendProposal.hs) and [ForgeFence](test/negative/ForgeFence.hs) must fail to compile. The 48 FX comparisons, 1,090 replay split points and 140 timing combinations remain in the suite.

The registry MVar models atomicity only within one running process. Opening another registry creates a separate authority. The lost-response protocol works while its registry survives. There is no disk recovery, codec, lease renewal, credential verification or background scheduler. Raw interpreter operations are still available to simulations and trusted hosts. They are outside the runtime's enforcement boundary. The callback itself remains trusted. The model and tests establish selected behaviours, not full equivalence or a production delivery guarantee.

**Future work.** Extract a persistence interface with conformance tests for atomic turn plus outbox commit, unknown commit outcomes, monotone grants, stale completion and receipt recovery. Keep SQL, clock implementation and receiver-specific operations outside the pure core.
