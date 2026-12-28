// One immutable publication. The relay can retry the same outbox row forever.
module Outbox {
  pure val workers = Set("Alice", "Bob")
  pure val key = "run-7/publish/draft-7/rev-1"
  type Decision = Open | Approved | Denied
  type Row = Absent | Pending | Done
  type Stage = Idle | Held | Waiting | Reply | Down

  type State = {
    // Sender database. The row contains the constant key and payload implicitly.
    decision: Decision, committed: bool, row: Row,
    // At most one live relay holds the row. A crash releases its claim.
    relay: str -> Stage,
    // One outstanding request per worker. Crashes do not retract messages.
    wire: Set[str],
    // Only the receiver can change these two fields.
    receipts: Set[str], writes: int,
    // Observer count and an environment flag for the progress experiment.
    sends: int, stable: bool,
  }
  var s: State

  action init = s' = {
    decision: Open, committed: false, row: Absent, relay: workers.mapBy(w => Idle),
    wire: Set(), receipts: Set(), writes: 0, sends: 0, stable: false,
  }

  // One authenticated decision slot. Repeated or conflicting resumes leave
  // the first durable decision, relay state and any pending request intact.
  action resume(answer: Decision): bool = all {
    answer != Open,
    s' = if (s.decision == Open) { ...s, decision: answer } else s,
  }
  action approve = resume(Approved)
  action deny = resume(Denied)

  // Both durable changes are in ONE transaction. No external I/O here.
  action enqueue = all {
    not(s.committed),
    s' = { ...s, committed: true, row: Pending },
  }

  action commit = all { s.decision == Approved, enqueue }

  // Negative control: the producer saved the turn and died before enqueueing.
  action tornCommit = all {
    s.decision == Approved, not(s.committed),
    s' = { ...s, committed: true },
  }

  // Saturation keeps the graph finite. Two means two OR MORE.
  pure def bump(n: int): int = if (n < 2) n + 1 else 2
  pure def live(st: Stage): bool = st == Held or st == Waiting or st == Reply
  val holders = workers.filter(w => live(s.relay.get(w)))

  action claim(w: str): bool = all {
    s.row == Pending, holders.size() == 0, s.relay.get(w) == Idle,
    // Never attribute an old reply to a new incarnation of the same worker.
    not(s.wire.contains(w)),
    s' = { ...s, relay: s.relay.set(w, Held) },
  }

  action send(w: str): bool = all {
    s.relay.get(w) == Held,
    s' = { ...s, relay: s.relay.set(w, Waiting),
           wire: s.wire.union(Set(w)), sends: bump(s.sends) },
  }

  // Delivery can occur after a crash, takeover or even Done. The receiver
  // atomically applies the mutation and remembers its key in the keyed policy.
  action deliver(w: str, keyed: bool): bool = all {
    s.wire.contains(w),
    {
      val duplicate = keyed and s.receipts.contains(key)
      val listening = s.relay.get(w) == Waiting
      s' = { ...s,
        wire: s.wire.exclude(Set(w)),
        relay: if (listening) s.relay.set(w, Reply) else s.relay,
        writes: if (duplicate) s.writes else bump(s.writes),
        receipts: if (keyed) s.receipts.union(Set(key)) else s.receipts,
      }
    },
  }

  // Even a duplicate gets a successful reply. Only its live relay can record it.
  action markDone(w: str): bool = all {
    s.relay.get(w) == Reply,
    s' = { ...s, row: Done, relay: s.relay.set(w, Idle) },
  }

  action crash(w: str): bool = all {
    not(s.stable), live(s.relay.get(w)),
    s' = { ...s, relay: s.relay.set(w, Down) },
  }

  action restart(w: str): bool = all {
    s.relay.get(w) == Down,
    s' = { ...s, relay: s.relay.set(w, Idle) },
  }

  // Loss includes detecting a timeout and releasing the relay's claim.
  action loseRequest(w: str): bool = all {
    not(s.stable), s.wire.contains(w),
    s' = { ...s, wire: s.wire.exclude(Set(w)),
      relay: if (s.relay.get(w) == Waiting) s.relay.set(w, Idle) else s.relay },
  }

  action loseReply(w: str): bool = all {
    not(s.stable), s.relay.get(w) == Reply,
    s' = { ...s, relay: s.relay.set(w, Idle) },
  }

  action stabilise = all { not(s.stable), s' = { ...s, stable: true } }
  action work(keyed: bool): bool = {
    nondet w = workers.oneOf()
    any { commit, claim(w), send(w), deliver(w, keyed), markDone(w), restart(w) }
  }
  action faults = {
    nondet w = workers.oneOf()
    any { crash(w), loseRequest(w), loseReply(w) }
  }
  action schedule(keyed: bool): bool = any { approve, deny, work(keyed), faults, stabilise, s' = s }
  action plain = schedule(false)
  action step = schedule(true)
  action broken = any { tornCommit, step }

  action premature = any { enqueue, step }

  val authorised = not(s.committed or s.sends > 0 or s.writes > 0) or s.decision == Approved
  val atomicOutbox = s.committed == (s.row != Absent)
  val atMostOneWrite = s.writes <= 1
  val atMostOneSend = s.sends <= 1
  val common = all {
    authorised, atomicOutbox, holders.size() <= 1,
    s.sends == 0 or s.committed, s.writes <= s.sends,
    s.row != Done or (s.writes > 0 and holders.size() == 0),
    workers.forall(w => s.relay.get(w) != Waiting or s.wire.contains(w)),
  }
  val keyedSafe = common and atMostOneWrite and ((s.writes == 1) == s.receipts.contains(key))
  val doneMeansDrained = s.row != Done or s.wire.size() == 0

  // Liveness is a property of entire executions, including infinite waiting.
  temporal complete = (s.row == Pending).leadsTo(s.row == Done)
  temporal fairWork = work(true).weakFair(Set(s))
  temporal fairAlone = fairWork.implies(complete)
  temporal stabilityAlone = eventually(s.stable).implies(complete)
  temporal afterRecovery = (eventually(s.stable) and fairWork).implies(complete)
  temporal plainAfterRecovery =
    (eventually(s.stable) and work(false).weakFair(Set(s))).implies(complete)

  run outboxUnapprovedTest = init.then(commit.fail())
  run outboxDeniedTest = init.then(deny).then(approve)
    .expect(s.decision == Denied and s.row == Absent and s.sends == 0)
  run outboxDeniedCommitTest = init.then(deny).then(approve).then(commit.fail())
  run outboxRetryTest = init.then(approve).then(approve).then(commit)
    .then(claim("Alice")).then(send("Alice")).then(approve).then(deny)
    .then(deliver("Alice", true)).then(markDone("Alice")).then(approve)
    .expect(s.decision == Approved and s.row == Done and s.writes == 1 and keyedSafe)
  run outboxDuplicateCommitTest = init.then(approve).then(commit).then(approve).then(commit.fail())
  run outboxAtomicTest = init.then(approve).then(commit)
    .expect(atomicOutbox and s.row == Pending and s.sends == 0)
  run outboxTornTest = init.then(approve).then(tornCommit).expect(not(atomicOutbox))
  run outboxNoPhantomTest = init.then(claim("Alice").fail())
  run outboxExclusiveTest = init.then(approve).then(commit).then(claim("Alice")).then(claim("Bob").fail())
  run outboxNoEarlyDoneTest = init.then(approve).then(commit).then(claim("Bob")).then(send("Bob"))
    .then(markDone("Bob").fail())

  // Alice leaves no request. Bob can finish the saved work.
  run outboxBeforeSendTest = init.then(approve).then(commit).then(claim("Alice")).then(crash("Alice"))
    .then(claim("Bob")).then(send("Bob")).then(deliver("Bob", false)).then(markDone("Bob"))
    .expect(s.row == Done and s.sends == 1 and s.writes == 1)

  // Same schedule, same payload, same sender database. Only the receiver varies.
  run outboxPlainTest = init.then(approve).then(commit)
    .then(claim("Alice")).then(send("Alice")).then(deliver("Alice", false)).then(crash("Alice"))
    .then(claim("Bob")).then(send("Bob")).then(deliver("Bob", false)).then(markDone("Bob"))
    .expect(s.row == Done and s.sends == 2 and s.writes == 2 and common)
  run outboxKeyedTest = init.then(approve).then(commit)
    .then(claim("Alice")).then(send("Alice")).then(deliver("Alice", true)).then(crash("Alice"))
    .then(claim("Bob")).then(send("Bob")).then(deliver("Bob", true)).then(markDone("Bob"))
    .expect(s.row == Done and s.sends == 2 and s.writes == 1 and keyedSafe)

  // Bob records Done while Alice's first request is still in flight.
  run outboxPendingWireTest = init.then(approve).then(commit)
    .then(claim("Alice")).then(send("Alice")).then(crash("Alice"))
    .then(claim("Bob")).then(send("Bob")).then(deliver("Bob", true)).then(markDone("Bob"))
    .expect(s.row == Done and s.wire == Set("Alice") and not(doneMeansDrained))
  run outboxLatePlainTest = init.then(approve).then(commit)
    .then(claim("Alice")).then(send("Alice")).then(crash("Alice"))
    .then(claim("Bob")).then(send("Bob")).then(deliver("Bob", false)).then(markDone("Bob"))
    .then(deliver("Alice", false)).expect(s.row == Done and s.writes == 2)
  run outboxLateKeyedTest = init.then(approve).then(commit)
    .then(claim("Alice")).then(send("Alice")).then(crash("Alice"))
    .then(claim("Bob")).then(send("Bob")).then(deliver("Bob", true)).then(markDone("Bob"))
    .then(deliver("Alice", true)).expect(s.row == Done and s.writes == 1 and keyedSafe)

  run outboxRestartTest = init.then(approve).then(commit)
    .then(claim("Alice")).then(send("Alice")).then(crash("Alice")).then(restart("Alice"))
    .then(claim("Alice").fail())
  run outboxRepeatedLossTest = init.then(approve).then(commit)
    .then(claim("Alice")).then(send("Alice")).then(loseRequest("Alice"))
    .then(claim("Bob")).then(send("Bob")).then(deliver("Bob", true)).then(loseReply("Bob"))
    .then(stabilise).then(claim("Alice")).then(send("Alice")).then(deliver("Alice", true))
    .then(markDone("Alice")).expect(s.row == Done and keyedSafe and s.writes == 1)
  run outboxCrashRestartTest = init.then(approve).then(commit).then(claim("Alice")).then(crash("Alice"))
    .then(claim("Bob")).then(crash("Bob")).then(stabilise).then(restart("Alice"))
    .then(claim("Alice")).then(send("Alice")).then(deliver("Alice", true)).then(markDone("Alice"))
    .expect(s.row == Done and keyedSafe)
  run outboxDoneTest = init.then(approve).then(commit).then(claim("Alice")).then(send("Alice"))
    .then(deliver("Alice", true)).then(markDone("Alice")).then(claim("Bob").fail())
}
