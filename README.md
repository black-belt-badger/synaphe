# Synaphe

Synaphe is the workflow engine in a family of four Haskell projects. The engine is designed to run ordinary business processes and agent workflows without importing a model client or database driver.

| Repository | Responsibility |
| --- | --- |
| [synaphe](https://github.com/black-belt-badger/synaphe) | Workflow decisions, scheduling, suspension, recovery, checkpoint contract and Quint models |
| [synaphe-ai](https://github.com/black-belt-badger/synaphe-ai) | Agent behaviour, model and memory interfaces, tool requests and provider adapters |
| [synaphe-persistence](https://github.com/black-belt-badger/synaphe-persistence) | Checkpoint storage implementations and adapter conformance tests |
| [synaphe-demo](https://github.com/black-belt-badger/synaphe-demo) | Executables, application policy, business records and integration examples |

The root package implements Synaphe v0.8.18. Start with the [review workflow](examples/review/Main.hs) and run `verification/review-app.sh` to build it against the root source distribution. See the [user guide](docs/user/README.md) for the engine tests and the [architecture](docs/developer/architecture/README.md) for package boundaries.
