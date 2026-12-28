# What survives an unexpected worker death?

An editor decides at tick 4. The deadline is tick 5. A new process starts at tick 6. With the same application and the same request, one test publishes the article and another expires it. The difference is which side of SQLite's commit the worker reached.

[SQLite driver](sqlite/README.md) · [Process supervisor](sqlite-lab/crash.py) · [FX and AI scenarios](sqlite-lab/Examples.hs) · [External receivers](sqlite-lab/Receivers.hs) · [Recorded results](evidence/kills.log)

## Run it

The tested Linux environment uses GHC 9.10.3, Cabal, Python 3 with sqlite3 and the bundled Haskell packages plus sqlite-simple 0.4.19.0 and direct-sqlite 2.3.29. The worker reports SQLite 3.45.0. Use a local filesystem. The supervisor needs POSIX pipes and SIGKILL and never contacts a bank, publisher or model service.

From this directory, fetch/build dependencies once if your Cabal cache is empty. The verification script runs offline.

```bash
cabal build all --enable-tests
bash verify.sh
```

For the SQLite suite and process tests alone, use the following commands.

```bash
cabal test synaphe-sqlite --test-show-details=direct
bash sqlite-lab/build.sh
python3 sqlite-lab/crash.py
```

The supervisor creates one temporary directory per case. Each one has its own workflow.sqlite. Each workflow file has a matching workflow.sqlite.continuity file. The domain examples also create receiver.sqlite. The supervisor discards these files after verification. The optional .build/cabal.config override lets the lab use a local build log path. No Synaphe source directory is added to the worker's import path. The app code uses the built library and SQLite packages.

## Where the process dies

The [test barrier](sqlite/src/Synaphe/Storage/SQLite/Internal.hs) is inside the real submission path. After all SQL mutations and just before COMMIT, or immediately after successful COMMIT and before returning Applied, the child writes a control marker, flushes it and blocks. This marker carries no receipt. The supervisor sends SIGKILL to that child and requires a signal exit. No Haskell exception handler, export, graceful shutdown or recovery callback runs in the victim. The supervisor checks journal presence before commit and absence after commit, then starts another Haskell process before any Python database inspection.

The caller retains its immutable request. Where the original plan or grant is necessary, the setup process saves that argument separately before submission. The replacement uses the same identity and bytes, and never reconstructs a new request from a later workflow state. These small caller files are not a database backup. The bank simulation has already delivered its reply to the inbox at the FX fill cut.

| Case | Expected observation after reopening |
|---|---|
| Before COMMIT | No receipt. The original request can apply once. A second cold open must replay the same result |
| After COMMIT, before worker acknowledgement | The original receipt exists. Exact resubmission returns Replayed. No fresh permission to send follows |
| Receiver committed before the workflow saw the answer | Synaphe knows execution was possible. The receiver's policy and independently committed evidence decide recovery |

The [command matrix](sqlite-lab/Process.hs) exercises both SQL boundaries for StartOrLoad, Admit, Publish, Reserve, Local, Acquire, Begin, Finish and ReserveDispatch. These 18 kills check the recovered outcome, all preceding receipts and the final row count. The following eight cases exercise actual example workflows. Each has a separate recovery process and another process that verifies the final state. The supervisor also runs integrity and foreign-key checks. A signal while SQLite itself is inside COMMIT, machine power loss and failover are outside this matrix. Separate tests below deliberately rewind closed files.

## FX · The bank has filled the order

The bookshop reserves money and receives an execution report. Its pending message is already durable at revision 5. Accepting that report advances the coordinator to revision 6 with a budget booking ready, but no relay job yet.

| Kill site | What the replacement does | Verified result |
|---|---|---|
| Before committing the fill turn | Finds revision 5 and the pending input, submits the caller's saved plan | Purchased at revision 9. Original fill receipt remains at 6 |
| After committing that turn, before acknowledgement | Recovers revision 6, replays the original result, discovers the unclaimed booking even with an empty relay | Same outcome, one booking call |
| After the independent budget receiver books the cost | Lets the lease expire. Another worker takes over and repeats the identical booking against the reservation | Two booking calls, one charge of 110300 USD cents. Budget version 2 accounts for one reservation and one booking |

The order remains owned after restart. A competing invoice cannot acquire it. Repeating the booking is safe because the receiver already recognizes that reservation and its terminal state. A second execution at the bank would be a different risk. These tests never resubmit the bank order.

## AI · Approval and execution are separate decisions

| Kill site | What survives | Verified result |
|---|---|---|
| Before committing approval admission at tick 4 | No admission. The reoffer receives tick 6 and loses to the timer at 5 | ExpiredApproval, zero tool calls |
| After committing admission at 4 | The original position wins on recovery at 6. Authorization still ends at 9 | Done, one publication |
| Before committing tool Begin at 6 | The lease is still valid. The exact Begin applies freshly once | Done, one publication |
| After committing Begin, before its caller learns that it won | Exposure exists. Replayed Begin suppresses the callback. At lease expiry the NoRepeat job needs review | The publisher atomically refuses future execution under the same key. Its final proof produces ExecutionExcluded, zero publications |
| After the publisher commits, before local Finish or business reply | The workflow sees the same uncertain exposure. The publisher already holds a final publication proof | Done, one publication, zero resends |

The last two cases are intentionally indistinguishable from the workflow's local evidence alone. An empty lookup does not prove that a delayed call cannot arrive. The demonstration publisher supports an atomic refuse-or-report operation. It returns an existing proof or durably closes the key against future use. Without that contract, an unanswered NoRepeat job may have to remain under investigation. Automatic recovery cannot manufacture a final answer.

## Independent workers

Two processes open their own connections before a common release signal. One race uses distinct invoice keys and a common bank order. Exactly one start returns Created and the other returns Owned. The second race submits an identical tool Begin from both processes. One caller enters the callback and the other observes replay. A third process checks the receiver's call count and finalizes the run from proof. No particular winner is assumed.

## Incomplete storage in 0.7.1

The [supervisor](sqlite-lab/crash.py) also runs seven isolated [damage tests](sqlite-lab/Examples.hs). In FX they remove an order owner, a negative receipt, a work summary or a schedule, or damage a history body. Existing handles and a cold reopen must all refuse service. In AI a missing message binding blocks the first callback. Restoring a pre-Begin workflow file with its current witness blocks a second callback. Restoring both old files requires the separate restore path and a trusted current resume point. The test retains that evidence outside the restored pair and checks one publication and one call. The [storage procedure](sqlite/README.md) explains the trust assumption.

## Evidence and limits

[Three Cabal suites](evidence/cabal.log) · [Original regression run](evidence/run.log) · [19 saved Quint trace comparisons](evidence/comparisons.log)

The tests use logical ticks for reproducible schedules. A separate sampled-clock test verifies persisted floors, backwards time rejection and historical lookup. The real application still needs an authoritative time source and receiver-side validation at execution. The budgets and publishing proofs are local simulations. The workflow and continuity files commit together. The simulated receiver commits separately.
