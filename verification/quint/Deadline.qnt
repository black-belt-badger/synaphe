// One open decision slot. Two distinct authenticated messages may be admitted.
// Times come from the same monotone authority as the timer. No client clocks.
module Deadline {
  type Decision = Open | Approved | Denied | Expired
  type Policy = WakeTime | Inclusive | PreferApprove | RevisionOnly | LogicalStart | Restamp | Guarded
  type State = {
    now: int, seq: int, aAt: int, aSeq: int, dAt: int, dSeq: int,
    // firstA is a history variable for the oracle alone.
    firstA: int, plan: int, winner: Decision, started: int,
  }
  var s: State
  pure val due = 5
  pure val absent = -1
  action init = s' = { now: 4, seq: 0, aAt: absent, dAt: absent,
    aSeq: absent, dSeq: absent, firstA: absent, plan: absent, winner: Open, started: absent }

  action advance(t: int): bool = all {
    t > s.now, Set(5,6,9).contains(t),
    s' = { ...s, now: t },
  }
  // Admission appends to the inbox without changing the workflow revision.
  // Entries can arrive after closure. They cannot reopen this slot.
  action approve = all {
    s.aAt == absent,
    s' = { ...s, seq: s.seq + 1, aAt: s.now, firstA: s.now, aSeq: s.seq + 1 },
  }
  // Same key and binding after a lost admission reply. Even an upsert that
  // keeps just one row is unsafe if it replaces the original admission time.
  action retryApproval(p: Policy): bool = all {
    s.aAt != absent, s.winner == Open,
    s' = if (p == Restamp) { ...s, aAt: s.now } else s,
  }
  action deny = all {
    s.dAt == absent,
    s' = { ...s, seq: s.seq + 1, dAt: s.now, dSeq: s.seq + 1 },
  }
  pure def eligible(t: int, p: Policy): bool =
    t != absent and (t < due or (p == Inclusive and t == due))
  def choose(p: Policy): Decision = {
    val a = eligible(s.aAt,p)
    val d = eligible(s.dAt,p)
    if (p == WakeTime and s.now >= due) Expired
    else if (a and (not(d) or s.aAt < s.dAt or
      (s.aAt == s.dAt and (p == PreferApprove or s.aSeq < s.dSeq)))) Approved
    else if (d) Denied
    else if (s.now >= due) Expired
    else Open
  }
  action process(p: Policy): bool = all {
    s.winner == Open, choose(p) != Open,
    s' = { ...s, winner: choose(p) },
  }

  // A scheduler may cache a timer while the mailbox looks empty.
  action prepare = all {
    s.winner == Open, s.seq == 0, s.now < due, s.plan == absent,
    s' = { ...s, plan: s.seq },
  }
  action crash = s' = { ...s, plan: absent }
  action fire(p: Policy): bool = all {
    s.winner == Open, s.plan != absent, s.now >= due,
    p == RevisionOnly or s.plan == s.seq,
    s' = { ...s, winner: Expired, plan: absent },
  }
  action start(p: Policy): bool = all {
    s.winner == Approved, s.started == absent,
    (if (p == LogicalStart) s.aAt else s.now) < s.aAt + 5,
    s' = { ...s, started: s.now },
  }
  action schedule(p: Policy): bool = {
    nondet t = Set(5,6,9).oneOf()
    any { approve, deny, retryApproval(p), advance(t), process(p), prepare, crash, fire(p), start(p), s' = s }
  }
  action timersFirst = schedule(WakeTime)
  action inclusive = schedule(Inclusive)
  action biased = schedule(PreferApprove)
  action stale = schedule(RevisionOnly)
  action logical = schedule(LogicalStart)
  action restamp = schedule(Restamp)
  action step = schedule(Guarded)

  // Independent oracle. Since time never regresses, row 1 is the only
  // possible winning message, including after a later append.
  val expected = if (s.aSeq == 1 and s.firstA < due) Approved
    else if (s.dSeq == 1 and s.dAt < due) Denied
    else if (s.now >= due) Expired else Open
  val ordered = s.winner == Open or s.winner == expected
  val freshStart = s.started == absent or
    (s.winner == Approved and s.started >= s.aAt and s.started < s.aAt + 5)
  val safe = ordered and freshStart and s.aAt == s.firstA

  run deadlineRetryTest = init.then(approve).then(crash).then(advance(6))
    .then(retryApproval(Guarded)).then(process(Guarded))
    .expect(safe and s.winner == Approved and s.seq == 1 and s.aAt == 4)
  run deadlineRestampTest = init.then(approve).then(advance(6))
    .then(retryApproval(Restamp)).then(process(Restamp))
    .expect(not(ordered) and s.winner == Expired and s.seq == 1)
  run deadlineOfflineTest = init.then(approve).then(crash).then(advance(6))
    .then(process(Guarded)).expect(s.winner == Approved).then(start(Guarded))
    .expect(safe and s.started == 6)
  run deadlineWakeTest = init.then(approve).then(advance(6)).then(process(WakeTime))
    .expect(s.winner == Expired and not(ordered))
  run deadlineTieTest = init.then(advance(5)).then(approve).then(process(Guarded))
    .expect(safe and s.winner == Expired).then(start(Guarded).fail())
  run deadlineInclusiveTest = init.then(advance(5)).then(approve).then(process(Inclusive))
    .expect(not(ordered))
  run deadlineLateTest = init.then(advance(6)).then(process(Guarded)).then(approve)
    .expect(safe and s.winner == Expired).then(process(Guarded).fail())
  run deadlineDenyTest = init.then(deny).then(approve).then(process(Guarded))
    .expect(safe and s.winner == Denied)
  run deadlineApproveTest = init.then(approve).then(deny).then(process(Guarded))
    .expect(safe and s.winner == Approved)
  run deadlineBiasTest = init.then(deny).then(approve).then(process(PreferApprove))
    .expect(not(ordered))
  run deadlinePlanTest = init.then(prepare).then(approve).then(advance(5))
    .then(fire(RevisionOnly)).expect(not(ordered))
  run deadlineReloadTest = init.then(prepare).then(approve).then(advance(5))
    .then(fire(Guarded).fail())
  run deadlineRecheckTest = init.then(prepare).then(approve).then(advance(5))
    .then(process(Guarded)).expect(safe and s.winner == Approved)
  run deadlineEmptyTest = init.then(prepare).then(advance(5)).then(fire(Guarded))
    .expect(safe and s.winner == Expired)
  run deadlineOldGrantTest = init.then(approve).then(advance(9)).then(process(Guarded))
    .expect(safe and s.winner == Approved).then(start(Guarded).fail())
  run deadlineLogicalTest = init.then(approve).then(advance(9)).then(process(Guarded))
    .then(start(LogicalStart)).expect(not(freshStart))
}
