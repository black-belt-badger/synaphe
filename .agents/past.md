# Decision history

- 2026-12-23 — Adopt one public repository so workflow semantics and agent integration can evolve together. Begin with module boundaries. Revisit package separation after the first two use cases exercise them.
- 2026-12-25 — [Decision #6](https://github.com/black-belt-badger/synaphe/issues/6) supersedes the single-repository plan. Keep the general engine here, with sibling AI and checkpoint adapter libraries and a separate demo application. This lets FX use the engine without model dependencies and agents run without a database. Package boundaries and execution guarantees remain open.
- 2026-12-26 — For [#8](https://github.com/black-belt-badger/synaphe/issues/8), keep the v0.8.18 research package outside the engine build. The [qualification report](../research/synaphe-v0.8.18/V018.md) records independent row recovery, the need for complete inventory checks and the measured cost of protecting recently reused histories. This candidate awaits delivery and has no published release.
- 2026-12-28 — [PR #9](https://github.com/black-belt-badger/synaphe/pull/9) merged the v0.8.18 research package at `eaba27c` after CI passed. [Issue #3](https://github.com/black-belt-badger/synaphe/issues/3) uses the existing Quint experiments to compare retries. The [delivery traces](../verification/quint/README.md) distinguish duplicate transport from duplicate business writes and make the receiver assumption explicit.

## 28 December 2026 · Engine adoption

The maintainer adopted v0.8.18 as the current engine for #12. The root package carries its implementation so application developers can build against the normal source distribution. The original qualification tree remains available for comparison.
