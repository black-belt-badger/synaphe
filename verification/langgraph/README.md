# LangGraph approval and replay

Two processes can both answer the same pending interrupt in strict mode.
In the schedule below, worker A approves publication and worker B denies it.
The latest checkpoint says `published=false` even though the receiver has
already published once. If both workers approve, the receiver publishes twice.

[TypeScript trace](fixtures/ts.jsonl) · [Python trace](fixtures/py.jsonl) · [Proposed Synaphe requirements](../../docs/developer/requirements/future.md#approval-and-recovery)

## Experiment

Both programs start from the same prepared filing draft. A parallel audit
returns `checked=true` while review asks for approval. Review logs each entry
before calling `interrupt`. Publication appends the draft ID to an independent
file and flushes it to disk. That deliberately simple receiver accepts repeats.
The fixture uses local SQLite, synchronous checkpoint durability and a single
thread ID. Each invocation runs in a new OS process.

| Subject | Graph | SQLite saver | Checkpoint package | Entry point |
| --- | --- | --- | --- | --- |
| Node 24.22.3 | @langchain/langgraph 1.8.2 | 1.1.1 | 1.2.3 | [probe.ts](probe.ts) · [npm lock](package-lock.json) |
| CPython 3.13.5 | langgraph 1.3.6 | 3.2.0 | 4.4.2 | [probe.py](probe.py) · [Python pins](requirements.txt) |

The probes pass the opt-in internal flag `__pregel_strict_resume` for the
strict cases. Each answer names the original interrupt ID, except the unknown
ID control. Both implementations check the pending set before processing the
answer. [TypeScript loop](https://github.com/langchain-ai/langgraphjs/blob/bb9e12c706d215198d4d77c400da400bc737f8e7/libs/langgraph-core/src/pregel/loop.ts#L1905) · [Python loop](https://github.com/langchain-ai/langgraph/blob/2d0dc8c66c5b11e74e58dbe7fa01a09b28158d26/libs/langgraph/langgraph/pregel/_loop.py#L1071)

### Reading the traces

Line numbers match across both JSONL files. `checkpoint` contains the latest
saver tuple's channel values. `step` is its metadata step. `values` and
`next` come from the public graph snapshot. `pending` lists channel/value
pairs for that checkpoint. `entries` counts node entries by retaining sorted
names, and `effects` lists receiver appends in order. The projection sorts
pending pairs and omits generated IDs, timestamps and unrelated metadata.
The probes check the interrupt ID across restart before removing it from the
trace. TypeScript also stores an empty `__pregel_tasks` channel.

| Lines | Observation in the pinned implementations |
| --- | --- |
| 1–2 | Pause and reopen agree. At step 0 the checkpoint contains the draft and routing markers. The interrupt and completed audit are pending writes. The public state already shows the audit result and only review remains runnable. |
| 3–5 | An unknown ID returns `not_pending`. A valid answer re-enters review, reuses the audit and publishes once. The checkpoint reaches step 2 with no next task. The same ID now returns `not_pending` under strict validation. |
| 6 | With strict validation disabled the duplicate returns normally and adds no effect. TypeScript records a pending `__resume__` write containing `["yes"]`. Python's pending list is empty. |
| 7 | A retryable exception immediately after the first receiver append triggers one configured node retry. The graph reports success with two receiver writes. |
| 8–9 | Exit 73 immediately after the append leaves one effect and a step 1 checkpoint with approval saved and publication runnable. Invoking with null input in a new process publishes again. |
| 10–12 | Two processes enter review on the same paused database. Both pass the interrupt before either node returns. A completes with yes. B then completes with no. Reopening shows B's denial and one existing effect. |
| 13–15 | The same barrier with two yes answers lets both publish. The last checkpoint records one Boolean success. The receiver log has two writes. |

The runner copies the closed step 0 database for each independent schedule.
For the races, each worker signals readiness **after** receiving its answer
from `interrupt`. The runner releases A, waits for completion and only then
releases B. This demonstrates one reachable ordering. It measures neither
race frequency nor behavior under a hosted scheduler.

## Nanolize evidence

The 23 December Nanolize 1.1 experiment targeted LangGraph.js
[`bb9e12c7`](https://github.com/langchain-ai/langgraphjs/tree/bb9e12c706d215198d4d77c400da400bc737f8e7).
Its two checks compared Vitest exit status. The original runs and a fresh
run of the same three files at that revision passed 29 core tests and five
SQLite tests. The published TypeScript packages above match the versions
declared at that revision. The cross-language traces are new measurements.

| Reviewed capability | Original source and test coverage | Fresh probe |
| --- | --- | --- |
| Pause a node | [interrupt](https://github.com/langchain-ai/langgraphjs/blob/bb9e12c706d215198d4d77c400da400bc737f8e7/libs/langgraph-core/src/interrupt.ts#L92) · [interrupt tests](https://github.com/langchain-ai/langgraphjs/blob/bb9e12c706d215198d4d77c400da400bc737f8e7/libs/langgraph-core/src/tests/interrupt.test.ts) | Lines 1–2 |
| Save state and pending writes | [saver interface](https://github.com/langchain-ai/langgraphjs/blob/bb9e12c706d215198d4d77c400da400bc737f8e7/libs/checkpoint/src/base.ts) · [checkpoint tests](https://github.com/langchain-ai/langgraphjs/blob/bb9e12c706d215198d4d77c400da400bc737f8e7/libs/checkpoint-sqlite/src/tests/checkpoints.test.ts#L152) | Lines 1–2 and 8 |
| Persist checkpoints in SQLite | [SQLite saver](https://github.com/langchain-ai/langgraphjs/blob/bb9e12c706d215198d4d77c400da400bc737f8e7/libs/checkpoint-sqlite/src/index.ts#L237) · [round trip](https://github.com/langchain-ai/langgraphjs/blob/bb9e12c706d215198d4d77c400da400bc737f8e7/libs/checkpoint-sqlite/src/tests/checkpoints.test.ts#L48) | Lines 2, 8–9, 12 and 15 |
| Re-enter a paused task | [loop](https://github.com/langchain-ai/langgraphjs/blob/bb9e12c706d215198d4d77c400da400bc737f8e7/libs/langgraph-core/src/pregel/loop.ts#L1905) · [retry test](https://github.com/langchain-ai/langgraphjs/blob/bb9e12c706d215198d4d77c400da400bc737f8e7/libs/langgraph-core/src/tests/strict_resume.test.ts#L295) | Lines 4 and 7 |
| Validate pending IDs | [strict check](https://github.com/langchain-ai/langgraphjs/blob/bb9e12c706d215198d4d77c400da400bc737f8e7/libs/langgraph-core/src/pregel/loop.ts#L2590) · [answered ID test](https://github.com/langchain-ai/langgraphjs/blob/bb9e12c706d215198d4d77c400da400bc737f8e7/libs/langgraph-core/src/tests/strict_resume.test.ts#L119) | Lines 3–6 and 10–15 |

**Verified scope.** The saved review recorded zero unmapped production files
after contract compilation. The job reached a frozen checkpoint and the last
recorded phase was `refactoring`. The retained record contains no final
candidate comparison. Rewrite equivalence remains unverified for all five
capabilities. The earlier warning about generating an additional strict
resume check coexisted with the passing upstream strict suite.

**Carried code.** The sixth group assigned 615 surrounding production files
to carry unchanged. This establishes intended scope. It supplies no test
result for those files or proof of the delivered file contents.

**Gaps.** The prior experiment targeted TypeScript. Its exit-only comparison
cannot establish the exact state transitions above. This study leaves nested
graphs, historical checkpoint targeting, arbitrary reducers, distributed
schedulers and other backends open. The crash probe terminates a process,
with the OS and both files still available.

## Reproduce the traces

Run from this directory on Linux with Bash, GNU timeout, jq 1.7, Node 24,
npm, Python 3.13 with venv and SQLite. The SQLite native module may need
a C++ build toolchain. Each run compares fresh output with the matching
fixture. Use `--export` as a second argument only to replace a fixture
deliberately.

```bash
npm ci
python3 -m venv .venv
.venv/bin/python -m pip install -r requirements.txt
bash run.sh ts
bash run.sh py
```

To repeat the original checks, start in a clean LangGraph.js checkout at
`bb9e12c706d215198d4d77c400da400bc737f8e7` with Node 24 and Corepack.
The upstream workspace pins pnpm 10.27.0.

```bash
PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1 corepack pnpm --filter @langchain/langgraph... --filter @langchain/langgraph-checkpoint-sqlite... install --frozen-lockfile
corepack enable --install-directory node_modules/.bin pnpm
corepack pnpm --filter @langchain/langgraph-checkpoint --filter @langchain/langgraph-sdk run build:internal
node libs/langgraph-core/node_modules/vitest/vitest.mjs run --root libs/langgraph-core src/tests/strict_resume.test.ts src/tests/interrupt.test.ts
node libs/checkpoint-sqlite/node_modules/vitest/vitest.mjs run --root libs/checkpoint-sqlite src/tests/checkpoints.test.ts
```
