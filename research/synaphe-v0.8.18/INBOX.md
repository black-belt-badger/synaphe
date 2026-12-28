> Historical v0.5 lesson. The [v0.5.1 host migration](BUSY.md) replaces the recovery loop, commit checks and reply handoff described below. The [v0.5 baseline](../synaphe-v0.5/README.md) retains the original API.

# Synaphe 0.5 · The caller heard nothing. What happened?

An editor approves publication at tick 4. The dashboard loses the response. A worker wakes at 6, after the deadline at 5. The editor presses Approve again. If the first approval reached the store, it still wins. The retry cannot move it to tick 6.

[Runnable examples](examples/InboxDemo.hs) · [Regression tests](test/InboxSpec.hs) · [Host exports](src/Synaphe/Runtime.hs) · [Implementation](src/Synaphe/Runtime/Internal.hs) · [Quint lesson](../synaphe-quint/V05.md)

## Two separate acknowledgements

**Admission** tells a sender that the host has stored the envelope. **Resolution** tells it what the workflow did with that envelope. The first can succeed even when the second records a rejection. A transport ACK from an outgoing adapter is a third, independent observation.

The reference host retains the registry in memory. A worker can lose its local state, reconnect with `startOrLoad` and recover. Destroying the registry destroys the evidence. A future backend must make the two state transitions below durable before replying.

### 1. Accept an external input

```haskell
let key = MessageKey "press" "dashboard" "7"
    msg = SignalTo slot (A.Approved A.Owner A.example)
admission <- admit store key msg
```

The example host trusts the caller to authenticate the tenant and source, authorize access to the run, validate the wire format and supply a stable ID. A bank response uses `ReplyTo orderEffect (S.BankReply report)`. The host assigns the time and sequence. Nothing in the input API accepts a client timestamp or dispatch authority.

| Result | Meaning | Host action |
|---|---|---|
| `Fresh pos` | First insertion | Acknowledge admission, arrange processing |
| `PendingAt pos` | Exact retry, still awaiting a turn | Keep the original position |
| `Processed pos result` | Exact retry after resolution | Return that saved result |
| `KeyConflict` | Different binding for an existing key | Reject reuse and preserve the original |
| `WrongRun` | The destination does not belong to this handle | Reject before inserting anything |

The key is unique across **all runs of one registry**. It binds the message kind, complete effect address and event value. Equality uses the event's `Eq` instance. Production adapters need stable canonical equality covering schema and business data. A different ID with the same body is a fresh admission. The application still decides whether it repeats a previous decision or reports the same execution. Separate registries have independent key spaces.

### 2. Select and commit work

```haskell
view <- readView store
Right (Just (trigger, candidate)) <- pure (nextTurn view)
result <- commit candidate
```

This shows the single-step success path for a worker with work available. `Right Nothing` means idle. A host should surface an outer `Left` as a scheduling error. For normal draining, `catchUp store` repeats selection until idle and returns this worker's committed trigger/result pairs in order. Other workers can win turns.

1. Merge the head of the pending inbox with the earliest due timer. Use logical time first, timers first at equality, then the existing `TimerId` order or per-run admission sequence. Recompute after each turn. In particular a historical alarm can create another alarm that is already due.
2. Run the existing pure interpreter at the winning logical time. A message admitted at 4 can issue a five-tick authorization ending at 9, even if a worker first sees it at 6. Starting a callback still uses the actual store clock.
3. Compare the observed clock, workflow revision and inbox version in the atomic write. An admission can invalidate a proposal while leaving the first two unchanged. An inbox-only rejection also invalidates older proposals.
4. Save the journal, state, timer changes, effects, surviving relay rows, consumption and immutable result together. An accepted turn returns `Saved receipt`. A definition fault is a committed result. An invalid or losing input returns `Skipped err` and records its rejection without advancing the workflow. A failed comparison returns `Reload` with no partial changes.

The FX fill installs one ready booking request. Claiming it creates the relay row in a later atomic turn. Both claim and dispatch are explicit. No network callback runs inside the inbox transaction. A pending observation or due timer takes precedence over new local controls and dispatch starts. An already-running callback may still report its transport result.

### 3. Recover a missing response

```haskell
saved <- lookupReceipt store (Message key)
reconciled <- recover store (Message key)
```

Use the first for a read-only query and the second to make progress if needed. Retain the trigger from `nextTurn` before submitting work. The analogous timer trigger is `Due timerId`. Timer identities include the run and single-use label, with the original attempt for response timers.

| Result of `recover` | Meaning |
|---|---|
| `Right (Just (Right receipt))` | Original accepted turn, even if the workflow has since advanced |
| `Right (Just (Left err))` | Stored rejection, including duplicate or conflict at the listener |
| `Right Nothing` | No retained result or presently actionable target |
| `Left err` | The scheduler could not prepare the next turn |

Recovery processes preceding work in order and stops when the target resolves. A missing receipt never proves that an earlier request cannot arrive. If admission itself is uncertain, repeat `admit` with the **same key and binding**. Never invent a second key as a recovery strategy. A pending target goes through the normal guarded commit path. Recovery cannot reapply a stale candidate unconditionally.

## What the two examples establish

| AI admission | Wake | Result | Publisher writes |
|---:|---:|---|---:|
| 4 | 6 | Done | 1 |
| 5 | 5 or 6 | ExpiredApproval | 0 |
| 6 | 6 | ExpiredApproval | 0 |
| 4 | 9 | AuthorizationExpired | 0 |

The last row distinguishes a timely decision from a right to execute later. The authorization is preserved, then its start window expires. Both the admission reply and the first turn reply are discarded in the example.

In FX, the bank fills the order at 6. A report is stored then, before the response timeout at 9. The demo drops the request before commit, drops the response after commit, delays an original worker until after a retry, or waits until booking completes before looking up the fill. Each schedule checks one execution, one booking claim, one booking callback and 110,300 cents spent. A repeated lookup returns **revision 6, Continuing**, while the purchase has reached **revision 9, Completed Purchased**. The first three turns reserve the budget, the next three place and confirm the order and the last three book the reservation.

## From counterexamples to regressions

| Quint failure | Haskell guard and regression |
|---|---|
| Bare IDs, payload matching, unchecked binding, early acknowledgement | `identity` and `competingRuns` check scoped admission, lost replies and conflicts across runs |
| Worker-time expiry, timestamp overwrite, inclusive deadline, biased decisions | `ai`, `decisionOrder` and `cascade` exercise both input orders, ties and historical alarms |
| Stale timer or control | `timerRace` and `dispatchBarrier` invalidate a plan on admission alone, including an unused lease |
| Dispatch using logical time | The wake-at-9 scenario starts no publication |
| Blind retry, split commit, consume first, latest receipt | `fx`, `recoveryRace`, `rejections` and `faultReceipt` check the observable states on either side of the atomic write |
| Repeated failure or no scheduling | The threaded test joins recovering workers after failures cease. The liveness argument remains conditional on stability and fair work |

The actual host only prepares due timers, so it cannot cache a future expiry at 4. The stale-plan regression instead admits a message while the clock stays at 5 and verifies that the prepared timer must reload. Another test admits the winning message at 4 and wakes the worker at 6. The checks cover complementary observations.

Run `bash check.sh > run.log && python3 compare.py run.log`. The comparison projects four AI and four FX runs onto saved Quint states, alongside nine earlier schedules. Model revisions abstract away local claims and dispatch. The late-input scenario checks the final decision under different polling orders. These are correspondence checks on selected observations. They do not prove equivalence or disk crash safety.

## Migration and limits

- [Synaphe](src/Synaphe.hs), the FX domain and both workflow definitions are unchanged. Authors still consume `Signalled`, `Answer` and `Alarm`. They never handle inbox keys or commit uncertainty.
- The host uses `propose` for `Claim`, `Retry` and `Cancel`. Direct `Reply`, `Signal` and `Fire` return `RequiresInbox`. Direct `BeginDispatch` still requires a lease. Add a `Skipped` branch to generic commit handlers. `catchUp` now drains both kinds of work, including due-at-now timers.
- The older forced schedules explicitly import [Synaphe.Runtime.Simulation](src/Synaphe/Runtime/Simulation.hs). Keep those unkeyed helpers out of application hosts. They preserve the old manual ordering experiments. A store with inbox or timer receipts refuses further unkeyed proposals.
- `restore` still checks the pure workflow history. The journal alone cannot reconstruct pending or rejected envelope bindings, admission times, receipt indexes or relay leases. Those belong in the future persistence contract.
- The implementation uses linear searches, one shared registry cell for run updates and unbounded retention. A production backend needs atomic uniqueness and ordering, stable clocks, retention rules, fair scheduling and safe recovery of the whole registry. External delivery still depends on the receiver's contract. No live service or disk database is involved.
