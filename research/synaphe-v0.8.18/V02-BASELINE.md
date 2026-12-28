# Reassessment before Quint

**Recommendation. Use v0.2 as the single-writer reference for a first Quint model. Keep the public API provisional.** The lifecycle now makes distinct predictions for an unsent order, an uncertain claim, and a confirmed exchange. The outstanding question is who owns a handoff after a crash or a race between workers.

## What the review turned into

| Earlier counterexample | Regression in this package |
|---|---|
| Update a private saga through a field label | [ForgeStage](test/negative/ForgeStage.hs) must fail compilation. Public selectors are ordinary functions. |
| Inject a retryable submission before reservation | [InjectOrder](test/negative/InjectOrder.hs) must fail compilation. [Lifecycle tests](test/Main.hs) also reject a mismatched invoice and check the first action. |
| Timer fires before dispatch | Only the absolute send-by limit exists until claim. Claim at 6 moves the next deadline to 9. |
| Dispatch remains possible after expiry | Claim at 7 is rejected. Firing the limit retires the order as Unsent and requests release. |
| Fill overtakes an inquiry | A queued inquiry becomes Withdrawn. A claimed read becomes Detached. Only booking remains ready. |
| Purchased leaves an active submission | Inquiry evidence resolves the original effect. Completion has no active submission. A matching late reply is a duplicate. |
| NoRecord leaves no recovery path | A scheduled escalation opens a listener. The hold remains until a confirmed report. |
| New code silently authorises a tool retry | Reject a new definition version or detect a changed decision at its original revision. [Golden](test/Golden.hs) supplies fixed approval data independent of the current definition. |
| Identical requests yield indistinguishable causes | [Protocol](test/Protocol.hs) returns the label of the winning branch for equal actions. |
| Rejected alarm blocks time forever | The due alarm produces a recorded internal fault. The run is terminal and offers no new handoff. |
| An empty wait cannot wake | Reject initial empty waits and waits that withdraw their last source. Explicit listeners remain valid. |

## Evidence

- 48 reference schedules compare both invoice results, requested actions in decision order, full budget and trade count. The simulator and adapter share the handwritten business rules.
- 564 replay split points in those schedules and 177 additional splits check prefixes and suffixes. These exercise trusted values in one process. They do not simulate disk recovery.
- 140 bounded combinations vary the send-by boundary, time of claim and response timeout. Each eligible claim checks both tie orders of reply and timeout. This is a grid of examples, not exhaustive verification of all executions.
- Extra scenarios cover stale attempts, earlier-attempt replies, late conflicting evidence, cross-run IDs, unauthorised review, a revised proposal, quote cutoff races and attempted abandonment of a write.

## The remaining counterexample

[Boundary.hs](examples/Boundary.hs) gives two workers the same approved tool request. One uses the live prefix and one reconstructs it from history. Both successfully propose attempt 1 under the same key. If both hosts act immediately there could be two calls. An illustrative atomic version gate accepts one proposal. This experiment performs no external calls and implements no real shared store.

A local version check still cannot stop an old worker that has already crossed the boundary. A crash immediately before a call and a crash immediately after the receiver committed can look identical. Any guarantee about economic effects must name its receiver assumptions.

## Scope of the first model

Use one run, two workers, one write, one timer and an optional lookup. Include an unreliable channel and a receiver that can be configured either to retain a completion record or to offer no deduplication. Abstract the Haskell payloads to small values. Compare public observations against the reference after each accepted turn.

1. Require one accepted transition per expected revision. Commit the input position, effect updates, workflow state and deadlines together. A loser must never publish a candidate handoff.
2. Explore crashes before claim, after a committed claim, after the recipient acts and before the reply is recorded. Delay an old worker beyond takeover.
3. Check safety separately for each receiver contract. No claim after the limit. No second unsafe attempt after uncertainty. No hold release on silence. No tool execution for a different or expired proposal. A recipient retaining the business key must apply at most one business mutation per intent.
4. State fairness, timer and receiver assumptions for progress. Unresolved review is an allowed outcome when external evidence never arrives.

**Decisions still open.** How should a host recover a committed claim that may never have been sent? Which operations require recipient-side enforcement? What evidence permits takeover, reconciliation or manual closure? Settle these before choosing a storage adapter. No Quint model or production delivery guarantee is part of this package.
