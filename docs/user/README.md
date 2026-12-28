# Using Synaphe

Run `stack test` in this checkout to build the engine scaffold and run the ledger example and seven approval and recovery traces. The tests use committed fixtures, so they run without a database or Quint installation. See [the model checks](../../verification/quint/README.md) to reproduce the traces or compare plain and keyed retries.

See the [repository map](../developer/architecture/README.md) for the agent and storage libraries. The [demo application](https://github.com/black-belt-badger/synaphe-demo) lists the planned examples. Each project builds independently while the workflow API is under design.

For the local FX and AI experiments, follow the [research package instructions](../../research/README.md). They use separate Cabal builds and disposable databases.

To see how a completed publication can still be scheduled again after restart, compare the [TypeScript and Python approval traces](../../verification/langgraph/README.md). The fixtures can be read offline. Reproducing them uses the pinned LangGraph packages.
