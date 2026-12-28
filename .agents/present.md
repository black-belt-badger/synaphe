# Current state

Synaphe owns the workflow engine, checkpoint interface and recovery model. The [four-repository architecture](../docs/developer/architecture/README.md) assigns agents to synaphe-ai, concrete checkpoint stores to synaphe-persistence and application assembly to synaphe-demo. Keep the engine independent of all three.

The Stack and Hpack scaffold exposes an empty library. Its tests exercise ledger replay and [approval and recovery traces](../verification/quint/README.md) from six finite Quint models for [#3](https://github.com/black-belt-badger/synaphe/issues/3). The keyed delivery result assumes an atomic receiver that retains the business key across retries. The public workflow API remains under design. The [#2 LangGraph comparison](../verification/langgraph/README.md) supports [candidate EARS requirements](../docs/developer/requirements/future.md#approval-and-recovery) for approval and recovery. Issue #1 tracks provider evidence.

[PR #9](https://github.com/black-belt-badger/synaphe/pull/9) integrated the [v0.8.18 research candidate](../research/README.md) for #8. Its enrolled receiver, concrete stores and deterministic FX and AI fixtures are isolated experiments outside the Stack library.
