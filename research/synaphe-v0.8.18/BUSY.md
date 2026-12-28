# Synaphe 0.5.1 · A turn for dispatch

[Quint lesson](../synaphe-quint/Busy.md) · [Host exports](src/Synaphe/Runtime.hs) · [Implementation](src/Synaphe/Runtime/Internal.hs) · [AI example](examples/BusyDemo.hs) · [FX example](examples/InboxDemo.hs) · [Regressions](test/BusySpec.hs)

The two workers can commit every message they read and still leave a bank booking waiting forever. Decide where the dispatch belongs in the order of work. A retry limit alone cannot do that.

## Try it

Run from this directory with GHC 9.10.3, Bash and Python 3.

```bash
bash check.sh > run.log && python3 compare.py run.log
grep '^Busy ' run.log
```

| Haskell output | Observation at the dispatch decision |
|---|---|
| `Busy Ordered  Started 2` | Both earlier entries were resolved. Two later entries remain pending when Alice starts |
| `Busy Stop  Withdrawn 1` | The second earlier entry cancelled the publication. One later entry remains pending |

The trace comparison reads the saved Quint ITF witnesses. It checks 19 selected outcomes, including the previous 17. It compares observations across different levels of detail. It cannot prove that the two implementations have identical behaviors.

## The new decision for a host

Suppose a publication is already authorized. The host can ask for a dispatch opportunity before claiming it or while it is claimed. Record the last admitted sequence under the same lock as admission. Repeating the request for the same target and policy returns the existing position without moving it or extending its lifetime. A different target must wait.

```haskell
Right cut <- requestDispatch store KeepOpen tool 1
-- Run one worker step, then return to the host's scheduling loop.
result <- driveOne store
```

A worker processes the entries through `throughSequence cut` in order, including rejections. An intervening due timer still takes its normal place. When the opportunity is first, `DispatchReady k` asks the host to service it. For a queued request, propose and commit `Claim k`. For an already claimed request take the current attempt from `pendingDispatch`. Use `acquire` and `dispatch` in either case. Every result must still be checked. The slot is shared, so another worker can win. The lease, operation, status, time limit and queue are rechecked at dispatch start. The callback runs outside the lock. A retry of a prior receipt never grants permission to call it again.

**This changes cancellation ordering.** A keyed cancellation ahead of the slot can withdraw a tool even as new mail arrives. One admitted behind a live slot can receive `ExecutionPossible` once the start wins, even if it arrived before the callback ran. Admission only confirms a queue position. For a product that promises to honor every cancellation accepted before physical dispatch, leave this policy off or explicitly gate admission. A receiver must enforce any stronger business cutoff. The default without a slot preserves the conservative drain-first behavior.

| Choice | Newly arriving messages | What limits the wait |
|---|---|---|
| No request | Admitted as usual | A continuously nonempty queue can starve dispatch |
| `KeepOpen k 1` | Admitted behind the marker | The position lasts only for the current logical tick |
| `PauseFresh k n` | New keys receive `TryLater`. Exact retries still return the stored position or outcome | Intake resumes on start, retirement or the exclusive end tick. Requires a positive duration and a moving host clock |

`TryLater` creates no position. A sender must retain the original envelope and use the same key on retry. PauseFresh applies to all fresh inputs for this run, including cancellations and replies. Use it only with a protocol that permits deferral. It does not preserve the time of a failed admission.

**Why only one tick with KeepOpen?** Suppose the marker and a later message both enter at tick 4. Starting at 6 and then interpreting that message at 4 would reverse workflow time. On a tick change we let the position lapse. Pending mail again blocks start. A previously acquired lease alone cannot bypass it. Expiring the position does not itself cancel the effect. A longer reservation can use PauseFresh because it admits no newer entries to backdate. Never hold the clock still to win the race.

## What changed at the atomic boundary

1. **Admission** binds one key to the run, target, kind and event. Send client cancellations through `admit store key (CancelRequest k)` for a recoverable result. Human review uses `admitSignal` to require an open listener on first admission. Existing bindings are checked before listener status and backpressure. Generic `admit` still supports buffering. The trusted application must choose the correct path and authenticate the caller.
2. **Turn publication** checks the workflow revision and recomputes the winning trigger under the lock. The identity of each bound input and single-use timer is stable. An append behind that winner is harmless. Consuming a rejected entry changes the winner even though the revision is unchanged. Install the result into the live mailbox and preserve unrelated live relay state. Local controls keep the stricter clock and mailbox checks except for a claim at the front of a valid slot.
3. **Dispatch** checks queue eligibility at acquisition and again at start. Beginning possible execution retires the opportunity before running the callback. A new message can be admitted in the callback. A missed send-by deadline or an expired lease still blocks the start. The compatibility helpers in Simulation reject legacy grants on inbox-managed work. Keep simulation code out of live adapters.
4. **Reply handoff** in the AI and FX examples now admits a keyed observation inside the callback before returning `Accepted`. There remains a gap between an external mutation and admission. A receiver must retain evidence. `unanswered view` exposes in-flight MustResolve obligations, including ones whose transport says Delivered. Check for pending evidence before retrying. In the lost FX reservation test the host retries the same operation at tick 100, obtains the original result, and queues release. The budget changed only once. Never infer permission to repeat a NoRepeat bank order or tool invocation from silence.

## Reading evidence versus doing work

| v0.5.1 call | Meaning |
|---|---|
| `readMessage store key` | NotObserved, MessagePending with its original position, or Settled with the original rejection or receipt |
| `readTimer store timer` | TimerUnknown, TimerScheduled with due time, Fired with receipt, or Superseded |
| `driveOne store` | One scheduling attempt. Idle, Advanced, Contended, DispatchReady or SchedulerError |
| `driveUntil store n trigger` | Reached, Inactive, NeedsDispatch, BudgetExhausted or DriveError. Each attempted step consumes budget, including contention. Existing evidence is returned even at zero budget |
| `driveOneWith submit store` | A trusted submission adapter reports Acknowledged, DefinitelyAborted or InDoubt. The latter two produce Aborted or Paused with the run and actual trigger attempted |

Use the two read calls for polling. Neither advances time or processes an earlier message. Inactive is a worker observation. It says nothing about why a timer disappeared. Missing evidence does not establish rollback. Re-offer the same envelope when admission is uncertain. After an uncertain turn, read the checkpoint and resume through normal ordering. Do not retry under a newly minted identity. The submission hook models lost write replies for a single scheduled turn. The ordinary in-memory path always acknowledges a returned write. The runtime has no durable read-failure, retention or connection-loss protocol yet.

`catchUp` and `recover` have left the public API. The bounded `drainFixture` in InboxDemo exists only to simplify finite tests. `nextTurn` is a low-level proposal selector. Its empty result can mean a relay is due. Use `driveOne` to distinguish that from an idle run.

## What to preserve when adding storage

The original [review](../v0.5-api-review/README.md) recorded eight probes. The new tests cover read-only timer status, stable-head progress, keyed cancellation, lost budget evidence, premature human replies, legacy leases, exception isolation and three distinct inbox states with identical workflow history. The tests also exercise both sides of an uncertain turn, simultaneous claims on the same lease and a deferred arrival after the slot expires.

The [author module](src/Synaphe.hs), [pure interpreter](src/Synaphe/Deterministic.hs) and FX domain are unchanged. The in-memory host serializes registry updates with an MVar. It evaluates the update decision and outer result under exception protection, which handles the tested duplicate-comparison fault. It cannot force every nested user value or isolate the performance of separate runs.

A persistent backend must store or reconstruct the binding index, per-run admission sequence and clock, receipts including rejected entries, timer dispositions, outstanding jobs, lease generations, current opportunities and obligations. Store these changes atomically with the corresponding accepted history turn. A workflow journal alone cannot recover them. Preserve authoritative reads, define failure and retention semantics, and provide indexed work discovery before claiming crash recovery.

The Quint result assumes continued eligibility and fair useful work. This implementation supplies a place to dispatch, without a background scheduler. It cannot guarantee that an opportunity gets requested, that a worker acts before expiry, or that many effects get equal service. With frequent tick changes KeepOpen can repeatedly lapse. The next experiment should let time advance while two different effects request opportunities and the current lease holder disappears. Measure progress per effect before choosing a storage-wide scheduling policy.
