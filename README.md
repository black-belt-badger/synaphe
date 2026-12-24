# Synaphe

Synaphe is the workflow engine in a family of four Haskell projects. The engine is designed to run ordinary business processes and agent workflows without importing a model client or database driver.

| Repository | Responsibility |
| --- | --- |
| [synaphe](https://github.com/black-belt-badger/synaphe) | Workflow decisions, scheduling, suspension, recovery, checkpoint contract and Quint models |
| [synaphe-ai](https://github.com/black-belt-badger/synaphe-ai) | Agent behaviour, model and memory interfaces, tool requests and provider adapters |
| [synaphe-persistence](https://github.com/black-belt-badger/synaphe-persistence) | Checkpoint storage implementations and adapter conformance tests |
| [synaphe-demo](https://github.com/black-belt-badger/synaphe-demo) | Executables, application policy, business records and integration examples |

Start with the [architecture and diagrams](docs/developer/architecture/README.md). The repository boundaries are agreed. The libraries are scaffolds and the execution guarantees are under investigation.

Run `stack test` to build this package and run its discovered specifications. See [contributing](CONTRIBUTING.md) for the development workflow.
