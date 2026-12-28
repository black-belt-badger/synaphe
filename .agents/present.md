# Current state

Synaphe owns the workflow engine, checkpoint interface and recovery model. The [four-repository architecture](../docs/developer/architecture/README.md) assigns agents to synaphe-ai, concrete checkpoint stores to synaphe-persistence and application assembly to synaphe-demo. Keep the engine independent of all three.

The root package implements the v0.8.18 engine, including the deterministic transition and replay API, in-memory runtime, storage interface and worker. The [independent review app](../examples/review/Main.hs) consumes the packaged library. The [Quint schedules](../verification/quint/README.md) also run against the independent Haskell trace interpreter. The public runtime also runs all seven outbox schedules with a controlled receiver. The [bound replay experiment](../verification/binding/README.md) compares exact and conflicting starts against an independent Haskell ledger and the worker with memory and SQLite storage. The independent append-only driver runs the shared conformance suite against the packaged library.

The [qualification archive](../research/README.md) preserves the baseline, concrete database drivers, fenced receiver and recorded evidence. External write deduplication depends on the receiver atomically retaining a stable business key.
