# Decision history

- 2026-12-23 — Adopt one public repository so workflow semantics and agent integration can evolve together. Begin with module boundaries. Revisit package separation after the first two use cases exercise them.
- 2026-12-25 — [Decision #6](https://github.com/black-belt-badger/synaphe/issues/6) supersedes the single-repository plan. Keep the general engine here, with sibling AI and checkpoint adapter libraries and a separate demo application. This lets FX use the engine without model dependencies and agents run without a database. Package boundaries and execution guarantees remain open.
