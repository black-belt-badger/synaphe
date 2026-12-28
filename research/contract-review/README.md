# Which facts authorize recovery?

**R3 decision.** Keep the disposable loop available for repeat-tolerant calls and use application-managed durable steps as the strict reference. A reusable driver still has an open contract: a caller must be able to distinguish replay of the original request, a different request that happens to occupy the same storage slot, and a new authorization to act. Preserve all three distinctions in R4 before selecting a public API.

[R1](https://github.com/black-belt-badger/synaphe-demo/blob/477c1ed/docs/developer/requirements/reference-scenarios.md) supplies the five scenarios. [R2](https://github.com/black-belt-badger/synaphe-ai/blob/578a8f1/research/recovery/README.md) found identical functional outcomes for two durable representations over 67 fixed schedules. Its run directory identified one workflow, revision and receiver key. R3 deliberately changes those assumptions. The counterexamples below concern the candidate contracts. The Haskell engine, application receiver and storage adapter have separate controls.

## Caller and application

| Trace | Observation | Contract and owner |
| --- | --- | --- |
| Bounded agent stops after its final observation. Open its directory as a bulletin and resume. | Both R2 durable candidates published once with zero additional callbacks. The original task only requested a tool-assisted answer. R2 simulates approval for the bulletin. | The host binds a durable start to an authority, workflow family, definition and immutable input. A resumable AI driver must check the pending request before reading its response. The application supplies approval scoped to the intended action. |
| Save the invoice response A17. Change the fixture to return A18 before reopening. | Both resumed runs accepted the original A17 and both fresh runs rejected A18. | Replaying historical A17 is valid. Treating the replay as an answer to a changed input is ambiguous. Start a distinct run for changed intent. A separately reopened intent table rejects six changed bindings (family, context revision, codec, budget, action and arguments) and returns the original binding on an exact replay. The fixture guard assumes trusted, immutable values. |
| Race two starts for one bulletin. | The disposable loop ran six callbacks. Each durable candidate ran three. Every receiver held one accepted write. | Application and host choose whether duplicate cost is tolerable. For strict callers, claim a stable business start before paid work. Count attempts and effects separately. |
| Pause a filing after drafting from the 100 and 120 inputs, before publication. Replace the second value with 130 under the same evidence IDs. | The fixed-revision R2 receiver published the cached difference of 20. The revised inputs imply 30. | The application binds the decision to source revisions and draft, revalidates at publication, and requests a fresh review for a changed filing. Stable source names alone are insufficient. |

The engine already distinguishes a business start key, a versioned format and input frames. Its golden approval control swaps encoder and decoder together. Round trips still succeed, but a historical approval changes meaning and the compatibility check detects it. That control covers semantic schema drift even when the binary shape survives. Keep old observed decisions as oracles when changing provider decoders or validation rules. [Program registration](../../src/Synaphe/Storage/Program.hs) · [Golden frames](../../engine-tests/test/StorageGolden.hs)

## Receiver and provider

| Trace | Observation | Contract and owner |
| --- | --- | --- |
| Authorize an editor, revoke permission, then submit the bulletin correction. | The actual receiver rechecked permission inside its write transaction. There was no write or receipt. The deliberately broken preflight-only write created a second revision. | Authorization belongs to the application at the commit boundary. A worker grant, cached review decision or previously valid user session cannot stand in for it. |
| Replace an expired FX worker, then deliver an old packet after the replacement. | The runtime regression rejects dispatch with an expired unused grant. For an already-started callback it holds for review and accepts matching late evidence. The separate receiver model applied two effects with host-only fencing and one with a receiver generation check. | The engine owns fresh dispatch authority. The receiver enforces its fence atomically with mutation and needs stable-key deduplication for repeatable operations within an epoch. A delayed packet already outside the host remains possible. |
| Inject one internal retry into a three-callback bounded agent. | Every R2 candidate counted three callbacks and four simulated transport attempts. | The AI adapter declares retries or reports attempts. A strict cost contract needs enforceable transport policy. An opaque provider leaves actual billing uncertain. |
| Return valid invoice JSON, then cancel or truncate the response. | A parse-only control accepted both partial turns. A terminal-status check rejected both and accepted the completed control. The separate Ollama fixtures reject a complete-looking draft with a length cutoff. | The adapter establishes protocol completion before committing a final observation. The application still validates the invoice against the source. Transport progress belongs in diagnostics. |

The delayed-packet and partial-stream controls are small deterministic models. The worker takeover regression and bulletin transaction run actual Haskell code. The provider tests use scripted responses. [Runtime lease checks](../../engine-tests/test/RuntimeSpec.hs) · [Bulletin receiver](https://github.com/black-belt-badger/synaphe-demo/blob/477c1ed/app/Bulletin.hs) · [Ollama controls](https://github.com/black-belt-badger/synaphe-ai/blob/580fe4e/ollama/app/Fixtures.hs)

## Operator and storage

Initialize the real SQLite adapter, retain its original file pair, advance the authority clock and capture the new resume point. A restore using the current point succeeds on the current files. Replace both files with their older copies at the original paths. Routine reopen succeeds. Known restore with the independently retained current point refuses the rewind, as does a missing point. Supplying the old point also rolled back with the files accepts the old pair.

This is a custody limit. The adapter can compare two values. The operator must establish which witness is current, outside the rollback boundary, and fence old workers before recovery. Both files and their matching old witness can be internally consistent. A local checkpoint cannot establish whether a receiver processed a previously exposed action. [Restore contract](https://github.com/black-belt-badger/synaphe-persistence/blob/6a59c82/docs/developer/architecture/sqlite.md#continuity-and-recovery)

## R4 handoff

1. **Model request binding first.** Use two starts, two workflow families, one recorded response and one pending publication. Reuse an occupied ordinal across revisions in the broken model. Require that a conflicting start or different request cannot consume that response or authorize a write. Same-request replay must return the old decision with zero callbacks. Bind tool arguments and an immutable context reference as well as schema and rule versions.
2. **Cross authorization with late delivery.** Revoke between approval and application. Wake the old worker after takeover and vary packet arrival order. Require zero unauthorized writes and one net mutation only under an appropriate receiver contract. Include both a plain receiver and a transactionally keyed or fenced one.
3. **Keep uncertainty explicit.** After a committed dispatch intent, absence of an answer cannot distinguish zero attempts from a paid call that returned just before the crash. Preserve held work and consumed budget. Progress requires independent evidence or a deliberate new action. Repeat with a restored store and a separately retained current witness.

Promote a reusable API only if the independent agent and filing callers can satisfy those checks with less correctness-sensitive application code. The receiver and operator checks remain required across all driver designs.

## Reproduce

From the engine checkout, supply the parent directory of clones named synaphe-ai, synaphe-demo and synaphe-persistence. The script reads pinned revisions from Git, builds temporary copies of the Haskell fixtures and uses disposable databases. Use POSIX, Python 3.9 or later, Git, Stack and GHC 9.10.3.

```sh
bash research/contract-review/check.sh /path/to/repos
stack --system-ghc test
```

The Python probes assert exact counters and both conflicting and identical bindings. Broken controls must reproduce the stated unwanted behavior for the review to pass. The Haskell probes assert the actual receiver and restore results. To repeat the optional native-protocol checks, run `stack --system-ghc run ollama-review -- --fixtures` in the synaphe-ai Ollama checkout at 580fe4e.
