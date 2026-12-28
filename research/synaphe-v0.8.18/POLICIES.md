# Synaphe v0.5 · May we repeat this? Must we wait?

A bookshop can ask for order status again, then lose interest as soon as the original fill arrives. It can also repeat the command to book a reservation, but must wait for that booking to settle. Both operations support a repeat. Only the inquiry can be detached.

[Author API](src/Synaphe.hs) · [FX workflow](examples/Purchasing.hs) · [AI workflow](examples/Approval.hs) · [Six executable schedules](examples/ApprovalDemo.hs) · [Migration](#migration)

## Two independent choices

```haskell
data EndRule = MustResolve | MayDetach
data Repeat  = NoRepeat | SameOperationKey
data Policy  = Policy { endRule :: EndRule, repeatRule :: Repeat }
```

| Chosen policy | Example | If the response is missing |
|---|---|---|
| MustResolve, NoRepeat | Submit FX order or publish approved revision | Preserve uncertainty and seek a receipt or alternate evidence |
| MustResolve, SameOperationKey | Reserve, book or release budget | A host may repeat the immutable command. The obligation remains open |
| MayDetach, NoRepeat | Model call, notification, quote invitation | Stop waiting when appropriate without silently incurring a second call |
| MayDetach, SameOperationKey | Inquire about an order | A host can repeat the lookup under the original identity. A direct fill retires the inquiry |

The first choice governs explicit Detach and implicit cleanup at completion. Detach withdraws an unused request. After a start, it records that the caller has stopped waiting. A callback can still run. The same rule applies while a retry is pending and its predecessor might still complete. MustResolve always requires direct or alternate evidence, a proven withdrawal, or a continuing workflow that still owns the obligation.

The second choice controls both a logical Retry and takeover of an ambiguous send. Retry creates a fresh attempt with the same logical key and payload. Takeover of a started attempt changes the fence and preserves the existing response deadline. An unused lease can be replaced under either rule. NoRepeat blocks repetition after possible execution. Neither setting schedules an automatic resend.

The workflow declares the adapter's supported behaviour with a pure `capabilities :: a -> Policy` function. The interpreter checks `supports available requested` before installing each request. Requesting fewer permissions is legal. The publisher can deduplicate, but the AI workflow still requests NoRepeat. The host enforces that narrower policy. Unsupported requests fail initialisation or fault an accepted decision atomically. The journal includes the chosen policy. Changing either axis in a recorded request breaks replay of that decision.

The adapter declaration is a trusted application contract. Synaphe cannot verify the remote service. A repeatable bank lookup may return a different observation later. Only the first accepted reply settles that lookup. A later authoritative fill can still address the order itself. Likewise an adapter must distinguish a current budget status from a duplicate of an earlier command result.

### FX example

```haskell
Request submission (Policy MustResolve NoRepeat)
  a (Before (fromInteger expiry)) (Within 3)
send inquiry (Policy MayDetach SameOperationKey) lookupAction
```

The [FX regression](test/Main.hs) starts the order at 6 and asks for status at 9. It repeats the inquiry at 10 with the same logical effect ID and a new attempt. A fill for the original order at 11 detaches that inquiry, retires escalation and requests a single booking. A late missing-record response cannot undo the fill. The handwritten saga, bank, budget and reference simulator are unchanged.

## Three parts of human approval

The model proposes an action. The application checks that its ID, revision, tool and arguments match the requested publication. It commits the decision listener, deadline and optional notification in one turn.

1. **Notification.** The adapter receives `Notify proposal deadline` and may reply with NoticeSent or NoticeFailed. Neither outcome grants permission. A dashboard can show the pending review independently. The owner can decide before notification starts or after it fails. An outstanding notification is withdrawn or detached when the decision arrives. Already sent notifications should direct users to the current review state.
2. **Decision.** The one-shot address is `EffectId runId decisionSlot`. An authenticated owner submits an Approved or Denied signal bound to the exact proposal. A decision sent as a notification reply is rejected. An identical decision repeated at the same address is a duplicate. A contradictory decision conflicts. Use the original run and slot when retrying, even if a different listener has opened.
3. **Execution authorization.** An accepted approval creates an opaque [Authorization](examples/Authorization.hs) containing the pinned proposal, issue time and exclusive expiry. The workflow queues `RunTool grant`. The runtime checks the last permitted start. The [publisher](examples/Publisher.hs) also checks its own time as it applies the operation. A worker lease lets a worker try dispatch. It supplies no business authorization on its own.

The decision and authorization windows are separate application choices. This demonstration uses five logical ticks for each and a shared time scale. There is one approval round per publication revision. A new revision needs its own review. The calculation deliberately accepts a decision through the dashboard without requiring proof that a notification was delivered.

| Clock | Origin | Rule |
|---|---|---|
| Model first start | Workflow start | Start before tick +10 or finish ModelUnavailable |
| Model response | Recorded model dispatch | Wait 10 ticks, then abandon the proposal |
| Notification and decision | Proposal accepted | Send and decide strictly before tick +5. An equal-time decision loses even if the alarm has yet to fire |
| Permission to publish | Owner approves | Dispatch and first application must each occur strictly before tick +5 |
| Publisher response | Recorded tool dispatch | At +3 investigate. Continue accepting authoritative late evidence |

### What happens at expiry?

The [demo](examples/ApprovalDemo.hs) opens review at 0. Where applicable the owner approves at 2, making the last permitted execution tick 6. The four schedules that start the callback do so at 6. The response timer is due at 9.

| Schedule | Observation | Result | Publications |
|---|---|---|---:|
| DashboardFirst | Owner responds before notification | Done | 1 |
| FailedNotice | Delivery fails and the owner uses the dashboard | Done | 1 |
| NoDecision | Deadline passes without a response | ExpiredApproval | 0 |
| StartTooLate | A worker holds an unused lease at tick 7 | AuthorizationExpired | 0 |
| PacketTooLate | Dispatch starts at 6, first receiver arrival at 7 | ExecutionExcluded | 0 |
| LateProof | Publisher applies at 6, proof reaches the workflow at 10 | Done | 1 |

A first arrival after expiry records a permanent refusal in this publisher's ledger. That is a deliberate receiver policy for this immutable revision. A prior publication always retains its published receipt. Transport refusal alone cannot settle a tool. After dispatch, elapsed time gives the host no proof of non-execution. A real receiver that cannot record a final refusal must leave the outcome unresolved until evidence arrives.

The demo trusts the authenticated reviewer, the issuer, the caller supplying receiver time and the single simulated ledger. Opaque Haskell constructors prevent accidental misuse in ordinary code. They do not authenticate a remote principal or enforce agreement between clocks. A production integration needs its own authority verification, clock semantics, durable ledger and atomic enforcement at the receiver.

## Migration

- Replace Once with `Policy MustResolve NoRepeat`, Idempotent with `Policy MustResolve SameOperationKey`, and ReadOnly with `Policy MayDetach NoRepeat` for equivalent behaviour. Opt into the fourth combination only when supported.
- Add a trusted, pure capabilities function to Workflow, alongside settles. Check both choices for every action. Keep the existing transition signature.
- Send human decisions to the decision listener. Notification replies are delivery observations only. Submit the grant to the publisher with trusted receiver time.
- The package is 0.5.0.0. Purchase and quote collection now use definition 5 and approval uses 8. Old histories and approval events need the original interpreter or explicit migration. Never confer a new grant on an old approval by assuming a fresh timestamp.

Run `bash check.sh` for the [policy matrix](test/PolicySpec.hs), [approval checks](test/ApprovalSpec.hs), FX and AI regressions, demos and expected compilation failures. The separate `python3 compare.py` compares 17 observations with saved Quint traces. The new policy and authorization tests are Haskell simulations. See [the inbox and recovery protocol](INBOX.md) for admission, scheduled turns and receipt lookup.
