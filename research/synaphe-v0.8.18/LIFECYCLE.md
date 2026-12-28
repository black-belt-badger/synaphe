# The cancellation boundary

The sender can promise a withdrawal until it records the first possible external execution. The worker may hold a lease at that point. A lease is permission to try the start transition. Only a successful start allows entry to the adapter.

[Quint lesson](../synaphe-quint/Cancellation.md) · [Interpreter](src/Synaphe/Deterministic.hs) · [Runtime](src/Synaphe/Runtime.hs) · [FX and AI driver](examples/Cancellation.hs) · [Tests](test/CancellationSpec.hs)

## What is known at each step?

| Workflow observation | Relay row | What the host can do |
|---|---|---|
| Queued | Absent | Claim the request or ask the application to withdraw it |
| Claimed x | Pending | Obtain a grant or withdraw the unused attempt |
| Claimed x | Leased | Race local withdrawal against starting the callback |
| PossibleExecution x due | Sending | Wait for evidence. The receiver may still be untouched |
| PossibleExecution x due | Delivered | A transport acknowledgement was recorded. Still await the business result |
| Uncertain x | Retired | Seek a late reply, reconcile or retry under policy |
| RetryPending new previous | Pending or Leased | Accept a late result for the original intent. Starting the retry requires a fresh grant |
| Answered or Resolved | Retired | A direct reply or alternate evidence settled the request |
| Withdrawn or Unsent | Retired or absent | The request was withdrawn locally or reached its first-start cutoff without starting |

The workflow journal and relay have distinct responsibilities. Inspect the workflow with `lifecycle (inspect view)` and the grant or transport state with `outbox view`. A lease may already have expired even if still displayed in a row. Its holder must pass the atomic dispatch check. `pendingDispatch` reports pending first starts or retries. `inFlight` reports the latest attempt that could have executed, including one that timed out. A queued retry can appear alongside its predecessor.

## Cancellation protocol

An authenticated application handler proposes `Cancel effectId` against a view. For an eligible request the workflow receives `Cancelled label payload` and can reject the command or return a decision. The candidate is speculative until commit. Never perform a release or tell an operator that cancellation succeeded based on proposal alone.

```haskell
view <- readView store
case propose view (Cancel effectIdToStop) of
  Left ExecutionPossible -> investigate
  Left err               -> handleRejection err
  Right candidate        -> do
    result <- commit candidate
    case result of
      Reload  -> readAgain
      Skipped err -> handleRejection err
      Saved receipt -> inspectCommittedOutcome (committedOutcome receipt)
```

These handlers are schematic. A committed turn can itself be Faulted. The runnable driver checks the receipt and resulting effects. A committed cancellation removes the job in the same store update. Any outstanding grant then returns NotStarted. NotStarted describes that dispatch invocation alone. It does not prove that another worker never started.

If dispatch wins first, the host verifies the current attempt, owner, token, lease deadline, send cutoff and outstanding timers. In one atomic update it records BeginDispatch, increments the workflow revision, moves the row to Sending and arms the reply timer. A cancellation prepared earlier gets Reload even when both operations occur at the same tick. Re-reading now yields ExecutionPossible while unsettled. The callback runs outside the update. A crash even before the first network instruction leaves conservative evidence of possible execution.

The pure interpreter accepts BeginDispatch as a trusted replay fact. The public runtime rejects direct proposals with LeaseRequired. Claim and Retry return only an attempt ID. Neither a proposed decision, an ID, a replayed start nor an inspected payload is dispatch authority. The opaque lease is checked at the point of use. Authentication, authorization and receiver-specific checks remain application responsibilities.

The [explicit cleanup operations](COMPLETION.md) distinguish retiring optional waits and detachable calls from asserting withdrawal or settlement. Complete rejects outstanding MustResolve requests even before claim. A timeout, expired lease or refused transport ACK cannot authorize compensating an external mutation.

## Time, retries and evidence

- Before 7 stays active for a first claim until dispatch actually starts. At or after 7 no new callback may start. Firing the cutoff for a queued or never-started claim produces Unsent and Expired. An unused grant can no longer run.
- Within 3 starts at BeginDispatch. A claim at 5 and a start at 6 yield a reply deadline of 9. A lease takeover for the same exposed repeatable attempt keeps that deadline. A claim without a send limit can remain pending indefinitely until a worker starts it or the application cancels it. A response timeout is not a queue timeout.
- Only a potentially executed or uncertain SameOperationKey attempt can request a logical retry. The new attempt waits for dispatch. The previous response timer is retired. A late reply can settle the logical operation and retire the retry. If the new send window closes, RetryExpired leaves the prior attempt uncertain. It can never produce first-start expiry or justify a refund.
- A confirmed outcome requires application-validated business evidence. An authenticated negative finding may be inconclusive. The [receiver refusal lesson](../synaphe-quint/Refusal.md) explains what external cooperation can achieve after dispatch.
- The journal records ordered workflow inputs, including starts and accepted withdrawals. It excludes ephemeral grants and transport receipts. Replay recovers workflow knowledge without dispatch. Durable coordination across processes still needs a backend that preserves these atomic boundaries.

## Exercised schedules

Run `bash check.sh` here. Run `python3 compare.py` to compare selected Haskell outcomes with the companion Quint traces. The tests force both orders, exercise expired grants, timeouts, old attempts and lost callbacks, and run 100 two-thread races per invocation.

| Schedule | Bookshop after settlement | Approved AI publication |
|---|---|---|
| Withdraw queued, claimed or leased | Zero fills, $2,000 available after Release | WithdrawnBeforeStart, zero writes |
| Start wins and a report arrives after timeout | One fill, $1,103 booked, $897 available | Done, one publication |

The FX workflow uses the existing saga's proven-unsent path. Withdrawal queues the budget release. The hold remains until that release succeeds. After dispatch, a timeout instead enqueues a bank inquiry. In the late-fill schedule, booking replaces the stale inquiry. The AI workflow distinguishes local withdrawal from a receiver's permanent exclusion. The bank, saga and budget are unchanged. The publisher now checks [execution authorization](POLICIES.md).

## Compatibility

This is a breaking experimental revision of the local v0.4 candidate. The workflow definitions are now bookshop.purchase 5, bookshop.quotes 5 and tools.approval 8. The journal includes BeginDispatch and the outcome of each turn. Migrate old histories explicitly or use the earlier interpreter. An old claim alone cannot tell you whether the previous host executed an action. Treat unknown legacy claims conservatively.
