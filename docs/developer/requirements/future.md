# Future requirements

Track upstream evidence and candidate EARS requirements in research issues #1 and #2. Model recovery assumptions in #3 before promoting guarantees into current requirements.

## Approval and recovery

These candidate EARS requirements derive from the [LangGraph study](../../../verification/langgraph/README.md) for [#2](https://github.com/black-belt-badger/synaphe/issues/2). Each trace uses the same prepared filing and an independently recorded external effect.

**AR-1.** When a run reopens with a pending approval, Synaphe shall restore its original request identity and apply completed sibling writes exactly once before scheduling the remaining tasks.

Adopt the observed recovery behavior. Loading channel values alone would discard the completed audit. [TypeScript](../../../verification/langgraph/fixtures/ts.jsonl#L1-L2) · [Python](../../../verification/langgraph/fixtures/py.jsonl#L1-L2)

**AR-2.** When an answer names an unknown or consumed interrupt, Synaphe shall reject it without changing durable state or dispatching work.

Make strict ID validation the default. The opt-in upstream check detected stale answers. [TypeScript](../../../verification/langgraph/fixtures/ts.jsonl#L3-L5) · [Python](../../../verification/langgraph/fixtures/py.jsonl#L3-L5)

**AR-3.** When the same authenticated message key and payload are retried, Synaphe shall return the saved admission position or outcome without appending another answer.

Distinguish a transport retry from a new answer to a closed slot. The two default implementations disagree about the extra pending write. Use the existing [inbox model](../../../verification/quint/Inbox.qnt). [TypeScript](../../../verification/langgraph/fixtures/ts.jsonl#L4-L6) · [Python](../../../verification/langgraph/fixtures/py.jsonl#L4-L6)

**AR-4.** If an external action may have committed and no authoritative result is available, Synaphe shall hold the action for reconciliation unless the receiver supports atomic deduplication under the original business key.

Change the observed automatic retry. A recovered checkpoint can precede a completed publication. The [keyed receiver](../../../verification/quint/Outbox.qnt) makes repeating the request safe under its stated assumptions. [TypeScript](../../../verification/langgraph/fixtures/ts.jsonl#L7-L9) · [Python](../../../verification/langgraph/fixtures/py.jsonl#L7-L9)

**AR-5.** When workers offer conflicting answers to one open slot, Synaphe shall atomically check the run revision and slot readiness, commit one decision with its effect intent and report the conflict to the loser.

Strengthen the upstream pending-ID check. The observed denial hid an earlier publication. A stale decision must lose even if it passed validation before the winner committed. [TypeScript](../../../verification/langgraph/fixtures/ts.jsonl#L10-L12) · [Python](../../../verification/langgraph/fixtures/py.jsonl#L10-L12)

**AR-6.** When workers concurrently submit the same approval, Synaphe shall create at most one publication intent for that decision and return its recorded disposition to duplicate callers.

Change the observed two publications. Worker exclusion and receiver deduplication address separate failure windows. See the [competing claims model](../../../verification/quint/Snapshots.qnt). [TypeScript](../../../verification/langgraph/fixtures/ts.jsonl#L13-L15) · [Python](../../../verification/langgraph/fixtures/py.jsonl#L13-L15)
