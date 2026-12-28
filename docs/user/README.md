# Using Synaphe

Run `stack test` in this checkout to build the engine scaffold and run the replay example. The example uses an additive ledger as a test fixture. It does not write a checkpoint.

See the [repository map](../developer/architecture/README.md) for the agent and storage libraries. The [demo application](https://github.com/black-belt-badger/synaphe-demo) lists the planned examples. Each project builds independently while the workflow API is under design.

For the local FX and AI experiments, follow the [research package instructions](../../research/README.md). They use separate Cabal builds and disposable databases.
