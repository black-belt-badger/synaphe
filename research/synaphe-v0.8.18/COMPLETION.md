# Synaphe v0.5 · When is a workflow finished?

The author should get the same answer whether the worker has seen the request, claimed it, or acquired a lease. Only the first successful dispatch start changes what the author can safely promise.

[Author API](src/Synaphe.hs) · [Interpreter](src/Synaphe/Deterministic.hs) · [Runtime](src/Synaphe/Runtime.hs) · [Completion tests](test/CompletionSpec.hs) · [Order ownership](IDENTITY.md)

## One decision, one set of obligations

```haskell
data Decision s e a r
  = Await s [Effect a e]
  | Complete r
  | Finish r [Cleanup e]
```

`Complete r` has the semantics of `Finish r []`. A terminal decision cannot queue fresh effects. A continuing decision can interleave cleanup with new work via `Clean`. The interpreter evaluates the list in order. A definition fault records the triggering input and its consequences, but none of the proposed changes survive. The host checks revision, inbox version and time before installing the entire turn and retiring obsolete jobs.

| Disposition of a MustResolve request | Plain completion | Explicit action |
|---|---|---|
| Queued, claimed or leased without any start | Unresolved fault | WithdrawUnstarted can retire it |
| Possibly executed, timed out or awaiting retry | Unresolved fault | Keep waiting or settle from verified evidence |
| Already answered, resolved, withdrawn or expired before any start | Allowed | No further obligation |

MustResolve requests require settlement or confirmed non-dispatch. Local timers, listeners and MayDetach requests may be retired implicitly. An unused request is withdrawn. An exposed detachable request can still run. [Repeat permission](POLICIES.md) is independent.

### Use the operation that expresses the intended guarantee

| Cleanup | Rule |
|---|---|
| `Disarm k` | Retire the local timer named k |
| `StopListening k` | Retire the one-shot listener named k |
| `Detach k` | Stop waiting for a MayDetach request |
| `WithdrawUnstarted k` | Require an existing first request with no dispatch start. Unknown, closed and previously exposed targets fail |
| `Settle k e` | Require an exposed request and valid alternate evidence for its original action |

The first three support optional sibling cleanup. A missing or already retired sibling is harmless. A target of the wrong kind is a definition fault. The last two are strict assertions. They never silently succeed on missing work. A retry in the queue can still have an earlier attempt in flight.

```haskell
-- An author who knows the operation is still local may finish explicitly.
Finish WithdrawnBeforeStart [WithdrawUnstarted (Label "tool")]

-- After valid evidence from a separate channel, the AI workflow can finish.
Finish (outcomeFor proof) [Settle (Label "tool") (Reported proof)]
```

For an expected race with dispatch use the runtime's `Cancel` command. It asks the workflow to react only after eligibility is established, and commits the withdrawal together with that reaction. A stale proposal gets Reload. On a fresh view a possibly executed, unresolved request yields ExecutionPossible. A successful Cancel already retires the request, so the reaction must not withdraw it a second time. An unconditional author assertion about an exposed write is a definition fault. See [the lifecycle protocol](LIFECYCLE.md).

The bookshop's cancellation reaction queues Release and stays Continuing. Only a budget receipt can finish Returned. An approved publication with no dispatch can finish WithdrawnBeforeStart immediately. Neither outcome implies that a started remote call can be recalled.

## Alternate evidence belongs to the domain

A workflow now supplies `settles :: a -> e -> Bool`. Use `noSettlement` when only direct replies are allowed. For alternate evidence the interpreter passes the original immutable action and the proposed event. It also checks the lifecycle. Direct replies still go through `react`.

- [Purchasing](examples/Purchasing.hs) checks the report against the exact submitted order and its time constraints. Inquiry and manual evidence use Clean (Settle …) alongside sibling cleanup and the next budget action.
- [Approval](examples/Approval.hs) accepts a reported proof for the matching tool proposal. A lookup returning NoRecordYet keeps the workflow investigating. The regression deliberately bypasses this normal transition to check that the validator still rejects the empty lookup and a proof for another publication.

This pure check protects against accidental misuse of Settle. The application still owns the validator and the meaning of its result. It must authenticate external evidence and bind the returned business result correctly. The engine cannot prove that arbitrary author code is honest or that a receiver's ledger is authoritative.

## An accepted turn has an exact outcome

```haskell
result <- commit proposal
case result of
  Reload -> reReadAndDecide
  Skipped err -> reportInputRejection err
  Saved (Receipt rev Continuing attempt) -> continueAt rev attempt
  Saved (Receipt rev (Completed value) _) -> reportResult rev value
  Saved (Receipt rev (DefinitionFault problem) _) -> reportFault rev problem
```

The handlers are illustrative. Receipt fields are `committedRevision`, `committedOutcome` and `queuedAttempt`. The optional ID is present for a successful Claim or Retry. It grants no authority to send. A fresh input rejected by propose has no receipt. Reload never reports an uncommitted outcome. A definition fault is itself a committed turn. No second read is necessary to distinguish it from a successful completion. A later turn cannot change an earlier receipt.

`catchUp` returns the ordered trigger/result pairs for messages and timers this caller processed, including a possible terminal fault. Another caller may have committed other turns. Its result is not a full stream. Journal entries now include the disposition. Replay detects a changed settlement verdict even when the proposed cleanup is identical. Restoring history issues no delivery.

## Migration and checks

This local experimental release changes source and history formats. Add a settlement validator and an adapter capability declaration to each Workflow. See [policy migration](POLICIES.md#migration). Replace CompleteWith with Finish plus Settle, Reconcile with Clean plus Settle and CancelIfPending with the appropriate cleanup. Inspect commit dispositions. Existing code that needs only the old catch-up count can map length over the successful list. Switch bookshop hosts to the shared ownership-aware registry. Preserve existing invoice and order associations during a real migration.

Purchase and quote collection use definition version 5. Approval uses version 8. Keep the prior interpreter for old histories or migrate explicitly. There is no durable storage, historical binding importer or deduplication of lost commit responses in this candidate.

Run `bash check.sh` here for the regression suite, executable demos and seven intentionally invalid clients. The [terminal enqueue fixture](test/negative/EnqueueAtFinish.hs) must fail because a request is not a cleanup. Run `python3 compare.py` for the nine existing Quint trace comparisons. Those compare selected cancellation and refusal observations. The new completion and admission properties are Haskell tests.
