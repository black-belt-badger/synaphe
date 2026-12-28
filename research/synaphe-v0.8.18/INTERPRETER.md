# Synaphe 0.5 · Deterministic interpreter

A local Haskell API candidate. The engine is pure, depends only on `base`, and assumes one authoritative sequence of turns per run. It includes a bookshop FX saga and a simulated tool approval. No network, bank, database or model service is used.

[Original assessment](V02-BASELINE.md) · [Current runtime](README.md)

## Run the examples and regressions

With GHC 9.10.3, from this directory run

```sh
bash check.sh
```

The script compiles under `-Wall -Werror`, runs the tests and demo, and checks that seven invalid Haskell clients fail for the intended reasons. Alternatively run `cabal test --offline` and `cabal run synaphe-demo --offline`. The compile-failure checks are specific to the script. Hpack generates `synaphe.cabal` from `package.yaml`.

## Start with one order

At tick 5 the bookshop reserves $1,103. The bank's offer expires at 7. The shop allows three ticks for a reply once dispatch starts.

```haskell
Request (Label "order") (Policy MustResolve NoRepeat) (S.Submit order) (Before 7) (Within 3)
```

| What happens | What the engine knows | What the shop does |
|---|---|---|
| Nobody claims the order before 7 | The intent expired in the queue. No attempt exists. | Release the reservation. |
| A worker claims it but never starts by 7 | The unused attempt expired. | Release the reservation. |
| A worker starts dispatch at 6 | The reply timer is now due at 9. | Keep the reservation. |
| No reply by 9 | The exchange may have happened. | Ask about the same order. |
| The bank has no record | The order could still be travelling. | Retain the hold. Escalate at 13 if still unresolved. |
| A fill arrives before the inquiry leaves | The pending inquiry can be withdrawn. | Book once. |
| The inquiry confirms a fill | The original submission is resolved by alternate evidence. | Book once and retain the evidence. |

The separate [FX domain](domain/Saga.hs) imports no engine types. [Purchasing](examples/Purchasing.hs) translates the workflow's observations. [Bookshop](examples/Bookshop.hs) owns delivery timing and the synthetic bank and budget calls. The reference simulator still runs its own handwritten driver. The two paths share domain policy.

## The author-facing API

[Synaphe](src/Synaphe.hs) defines a workflow by a name and version, an initialiser from validated application input and a pure transition. The FX adapter accepts invoice, request ID and order. The first action is constructed by the saga. Callers cannot inject a different first action.

```haskell
data Workflow i s e a err r = Workflow
  { definition :: Definition
  , initialise :: Time -> i -> Either err (Decision s e a r)
  , react :: Transition s e a err r
  , settles :: a -> e -> Bool
  , capabilities :: a -> Policy
  }

type Transition s e a err r =
  Time -> s -> Cause a e -> Either err (Decision s e a r)
```

`Await s changes` adds or retires work. The list is applied in order as one decision. A wait with no remaining action, timer or listener is invalid. `Complete r` and `Finish r []` reject all open MustResolve requests. Use `Finish r cleanup` for explicit terminal cleanup. The same operations work via `Clean` in a continuing decision. See [completion and receipts](COMPLETION.md).

| Author command | Meaning |
|---|---|
| `send k policy action` | Queue without a deadline or response timeout. |
| `Request k policy action sendBy timeout` | Use `Before t` or `NoLimit`, and `Within n` or `NoTimeout`. Durations must be positive. |
| `After k n` | Arm a local timer when the decision is accepted. |
| `Listen k` | Wait for a separate, one-shot external signal. |
| `Clean (Disarm k)` or `Clean (StopListening k)` | Retire an optional timer or listener. |
| `Clean (Detach k)` | Withdraw unused MayDetach work or detach an exposed request with that permission. |
| `Clean (WithdrawUnstarted k)` | Assert that a request exists and has never started, then withdraw it. |
| `Clean (Settle k e)` | Resolve an exposed request using alternate evidence checked by settles. |

The [policy contract](POLICIES.md) separates closing an obligation from repeating it. MustResolve and MayDetach control completion. NoRepeat and SameOperationKey govern retries and takeover after dispatch. The workflow may narrow the declared adapter capabilities. Neither policy schedules an automatic resend.

## The pure simulation API

For a shared host use [startOrLoad](IDENTITY.md). The following pure functions support simulation and replay. A standalone call to start has no access to the business registry.

[Synaphe.Deterministic](src/Synaphe/Deterministic.hs) manages a session and an opaque run. The same run ID must never be reused for a different invocation. Each label is nonempty and single-use across all types of work within that run. Label distinct branches even when their payloads are equal. An effect ID pairs the run and label. Attempts are numbered from one. The order and reservation IDs remain business keys.

1. Call `start workflow runId time input`. Inspect `snapshot` for `status`, `revision`, `now`, `ready`, `pendingDispatch`, `inFlight`, `timers`, `listeners` and `lifecycle`.
2. Call `advance session (At time command)` with one ordered input. `Claim` and `Retry` return just an attempt on success. A trusted simulation records `BeginDispatch` separately. The shared runtime performs that turn inside `dispatch` after checking the grant. An application can propose `Cancel` before the first start. See [the cancellation protocol](LIFECYCLE.md).
3. Deliver a correlated `Reply`, an explicitly addressed `Signal` or a due `Fire`. An early timer, a skipped deadline and a backward clock are rejected. The pure interpreter accepts either order at the same tick. The [v0.5 host](INBOX.md) selects timers before messages, with FIFO among messages. The exclusive send-by guard always blocks claims and starts at the limit. A retry retires the previous response timer and arms its own only upon dispatch. A late reply can resolve the same logical effect.
4. Save `history session` as a value for tests. `restore wf h` verifies the definition, initial decision and each ordered turn. `resume saved h` checks the existing prefix and replays the suffix. Neither operation returns a delivery. [Harness](examples/Harness.hs) demonstrates the loop.

### Lifecycle and failures

```mermaid
stateDiagram-v2
  [*] --> Queued
  Queued --> Unsent: send-by limit
  Queued --> Withdrawn: cancel
  Queued --> Claimed: claim before limit
  Claimed --> Withdrawn: cancel
  Claimed --> Unsent: send-by limit
  Claimed --> PossibleExecution: BeginDispatch
  PossibleExecution --> Uncertain: reply timeout
  PossibleExecution --> RetryPending: permitted retry
  Uncertain --> RetryPending: permitted retry
  RetryPending --> PossibleExecution: BeginDispatch
  RetryPending --> Uncertain: retry cutoff
  RetryPending --> Answered: late reply
  RetryPending --> Resolved: alternate evidence
  PossibleExecution --> Answered: reply
  Uncertain --> Answered: late reply
  PossibleExecution --> Resolved: alternate evidence
  Uncertain --> Resolved: alternate evidence
  PossibleExecution --> Detached: stop waiting when permitted
  Uncertain --> Detached: stop waiting when permitted
```

Leases and transport acknowledgements live in the relay. The diagram shows workflow knowledge about one request. A retry retains knowledge of the previous start.

A duplicate with the same retained answer returns `Duplicate`. Contrary evidence returns `Conflict`. A malformed external observation returns `Rejected` and leaves the previous session intact. An internally generated clock event rejected by the workflow ends in `Faulted` with the event recorded. An invalid decision also faults. Faulted runs preserve evidence and cannot issue work. A bank refusal or a human denial is an ordinary business result.

[Approval](examples/Approval.hs) binds the decision to the exact proposal, including its revision, tool and arguments. Only the demo's Owner reviewer can approve or submit an investigation observation. A missing record installs a fresh listener. Only a matching receiver proof settles the publication. Approval must arrive strictly before the decision deadline. The publisher separately enforces execution expiry. A silent tool call times out and triggers an explicit review listener. Either a direct receiver report or a final receiver proof obtained during review can settle the call. A real host must authenticate people and evidence. The demo identities are fixtures.

## Replay limits

The history retains initial data, accepted inputs, revision numbers, dispositions and expected decisions including payloads, limits and retry policy. This checks drift on the observed path, even if a version tag is accidentally reused. It cannot certify code on unvisited paths, detect all interpreter changes or authenticate edited history. These are trusted in-memory values. There is no durable codec, migration service or storage protocol. The interpreter retains all dispositions and scans lists, which is suitable for the small reference runs.
