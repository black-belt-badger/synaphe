# Using Synaphe

The root Haskell package is `synaphe-0.8.18.0`. Define a versioned `Workflow` with pure initialisation and transition functions. A transition returns a decision and its typed effects. The host supplies time, interprets actions and delivers observations.

Run `verification/review-app.sh` from the repository root. It builds a source distribution and runs a separate [Haskell application](../../examples/review/Main.hs) against the unpacked package in a temporary project. The app reads one draft, waits for a reviewer, restores the recorded history and exercises approval, refusal and duplicate approval. The draft is read once.

Run `stack test` for the engine regressions, ledger and seven recorded recovery schedules. Run `verification/negative.sh` for the compile-time boundary tests. The [Quint instructions](../../verification/quint/README.md) reproduce the model checks.

For durable workers, the host supplies stable identities, retained intent and an effect interpreter. The [worker guide](../../research/synaphe-v0.8.18/WORKER.md) describes the contracts and limits. Concrete database adapters and the fenced receiver can be explored in the [qualification archive](../../research/README.md).

For adapter authors, the same source-distribution check builds a separate append-only driver and exercises the shared conformance laws. The [runtime trace mapping](../../verification/quint/README.md#replay-against-the-public-engine) shows how the public interfaces handle repeated decisions, worker takeover and delayed packets.
