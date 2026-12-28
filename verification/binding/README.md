# R4 · Can a recorded model response authorize publication?

[R3](../../research/contract-review/README.md) reopened an agent directory as a bulletin. Both R2 durable loops published from a saved observation without calling the model again. This experiment keeps the directory and ordinal occupied, changes one part of the request at a time, and observes the receiver while a real publication is pending.

| Operation | Returned to caller | Model callbacks so far | Receiver writes so far | Publication pending |
| --- | --- | ---: | ---: | --- |
| Record the invoice response | A17 | 1 | 0 | Yes |
| Reopen and replay exactly | A17 | 1 | 0 | Yes |
| Change family, context revision, codec, budget, action or arguments, separately | Conflict each time | 1 | 0 | Yes |
| Retry the original request | A17 | 1 | 0 | Yes |
| Explicitly service the original publication | — | 1 | 1 (A17) | No |
| Reopen, change context, then retry the original | Conflict, then A17 | 1 | 1 | No |

## What the three checks observe

[BoundReplay.qnt](../quint/BoundReplay.qnt) specializes the Inbox key comparison to one occupied ordinal. One original request and six distinct conflicting inputs represent the equality classes. There is one saved response, one pending publication and one publisher. Each replay and each publication is a separate atomic step. TLC explores arbitrary ordering, repetitions and reopens. The ordinal-only control returns A17 for a changed binding. The redispatch control enters the receiver on an exact replay. Each violates safety even if the model callback count stays at one.

[The exported schedule](../quint/fixtures/BoundReplay.tsv) records the input, caller-visible reply, cumulative model callbacks, cumulative receiver writes and pending flag at **every** state, including initialization and reopen. An independent pure Haskell ledger projects the same input sequence using full intent lookup. The runtime probe then compares each row against observations from the public storage port and worker. It runs once with memory freeze/reopen and once against a reopened SQLite database. The receiver records every write, including duplicates. The model returns A18 on a second invocation so a hidden recomputation is observable.

The Haskell host binds six concrete fields into canonical start input under a fixed business key and operation ID. It checks both the operation receipt and the business binding. On an exact match it reads A17 from the accepted reply in the stored mailbox. It also resubmits the previous worker Begin with its actual grant and checks that the receiver continuation is unreachable. The explicit publish step separately claims and dispatches the original action through the worker. Application code that has unrestricted access to the run and drives pending work on arbitrary lookups can still violate this boundary.

**Scope.** Safety requires no fairness. Progress in the example requires an explicit publisher visit, an available store, a valid grant and a responsive receiver. Reopen occurs between completed operations. This schedule does not establish progress after a lost callback, semantic equivalence of codecs, or exhaustive coverage of the Haskell implementation. The model and runtime agree at the exported boundaries. The disagreement with R2 is at the application lookup and dispatch boundary. A candidate resumable driver still needs to supply immutable request fields and keep historical reads separate from fresh authorization.

## Reproduce

From the engine checkout, run the following. The last command builds the engine under test alongside SQLite adapter commit `6a59c821`. An optional local synaphe-persistence checkout can supply that commit offline.

```bash
(cd verification/quint && npm ci --ignore-scripts && npm test && npm run verify -- binding)
bash verification/binding/check.sh
```
