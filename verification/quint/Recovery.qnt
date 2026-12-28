// One FX fill already admitted under a fixed key. A commit creates a local
// booking intent. A later turn can complete the purchase independently.
module Recovery {
  type Client = Ready | Waiting | Unknown | Known
  type Policy = Blind | Split | ConsumeFirst | Latest | Guarded
  type Receipt = Missing | ContinuingAt1 | PurchasedAt2
  type State = {
    // Durable store. intents counts insertions, including already sent ones.
    pending: bool, rev: int, intents: int, receipt: Receipt,
    // At most two indistinguishable commit requests can be in flight.
    wire: int, reply: bool, client: Client, answer: Receipt, stable: bool,
  }
  var s: State
  action init = s' = { pending: true, rev: 0, intents: 0, receipt: Missing,
    wire: 0, reply: false, client: Ready, answer: Missing, stable: false }
  action send = all {
    s.client == Ready, s.wire < 2,
    s' = { ...s, client: Waiting, wire: s.wire + 1 },
  }
  // Pretend the client lost its reply. The original request can still commit.
  action timeout = all {
    not(s.stable), s.client == Waiting,
    s' = { ...s, client: Unknown, reply: false },
  }
  // A crash can also destroy unprocessed requests and undelivered replies.
  action crash = all {
    not(s.stable),
    s' = { ...s, wire: 0, reply: false,
      client: if (s.client == Waiting) Unknown else s.client },
  }

  action commit(p: Policy): bool = all {
    s.wire > 0,
    {
      val delivered = { ...s, wire: s.wire - 1, reply: s.client == Waiting }
      // The durable check and write share one serialization point.
      s' = if (not(s.pending) and p != Blind) delivered
        else if (p == ConsumeFirst) { ...delivered, pending: false }
        else if (p == Split) { ...delivered, rev: 1, intents: 1 }
        else { ...delivered, rev: 1, intents: if (s.intents == 0) 1 else 2,
          pending: false, receipt: ContinuingAt1 }
    },
  }
  // The separate booking confirmation does not rewrite the fill's receipt.
  action finish = all {
    s.rev == 1, s.receipt == ContinuingAt1,
    s' = { ...s, rev: 2 },
  }
  action acknowledge = all {
    s.client == Waiting, s.reply, s.receipt != Missing,
    s' = { ...s, client: Known, answer: s.receipt, reply: false },
  }
  action lookup(p: Policy): bool = all {
    s.client == Unknown,
    // No receipt yet? Re-offer the SAME identity. An older copy may be live.
    s' = if (s.receipt == Missing) { ...s, client: Ready }
      else { ...s, client: Known,
        answer: if (p == Latest and s.rev == 2) PurchasedAt2 else s.receipt },
  }
  action stabilise = s' = { ...s, stable: true }
  action work(p: Policy): bool = any { send, commit(p), acknowledge, lookup(p) }
  action schedule(p: Policy): bool = any {
    work(p), finish, crash, timeout, stabilise, s' = s,
  }
  action blind = schedule(Blind)
  action split = schedule(Split)
  action consumeFirst = schedule(ConsumeFirst)
  action latest = schedule(Latest)
  action step = schedule(Guarded)

  val once = s.intents <= 1
  val atomicCommit = if (s.pending)
    s.rev == 0 and s.intents == 0 and s.receipt == Missing
    else Set(1,2).contains(s.rev) and s.intents == 1 and s.receipt == ContinuingAt1
  val honest = if (s.client == Known)
    s.answer == ContinuingAt1 and s.answer == s.receipt
    else s.answer == Missing
  val safe = once and atomicCommit and honest
  temporal complete = eventually(s.client == Known)
  temporal fairWork = work(Guarded).weakFair(Set(s))
  temporal fairAlone = fairWork.implies(complete)
  temporal stabilityAlone = eventually(s.stable).implies(complete)
  temporal recovered = (eventually(s.stable) and fairWork).implies(complete)

  run recoveryBeforeTest = init.then(send).then(crash)
    .expect(s.client == Unknown and s.pending and s.receipt == Missing)
    .then(lookup(Guarded)).then(send).then(commit(Guarded)).then(acknowledge)
    .expect(safe and s.client == Known and s.intents == 1)
  run recoveryAfterTest = init.then(send).then(commit(Guarded)).then(crash)
    .expect(s.client == Unknown and not(s.pending) and s.intents == 1)
    .then(lookup(Guarded)).expect(safe and s.client == Known and s.intents == 1)
  run recoveryRaceTest = init.then(send).then(timeout).then(lookup(Guarded))
    .then(send).expect(s.wire == 2).then(commit(Guarded)).then(acknowledge)
    .then(finish).then(commit(Guarded))
    .expect(safe and s.rev == 2 and s.intents == 1 and s.answer == ContinuingAt1)
  run recoveryBlindTest = init.then(send).then(timeout).then(lookup(Blind))
    .then(send).then(commit(Blind)).then(commit(Blind)).expect(not(once))
  run recoveryLateTest = init.then(send).then(timeout).then(commit(Guarded))
    .then(lookup(Guarded)).expect(safe and s.answer == ContinuingAt1)
  run recoverySplitTest = init.then(send).then(commit(Split))
    .expect(s.pending and s.intents == 1 and not(atomicCommit))
  run recoveryConsumeTest = init.then(send).then(commit(ConsumeFirst))
    .expect(not(s.pending) and s.intents == 0 and not(atomicCommit))
  run recoveryReceiptTest = init.then(send).then(commit(Guarded)).then(crash)
    .then(finish).then(lookup(Guarded)).expect(safe and s.rev == 2 and s.answer == ContinuingAt1)
  run recoveryLatestTest = init.then(send).then(commit(Latest)).then(crash)
    .then(finish).then(lookup(Latest)).expect(not(honest))
  run recoveryStableTest = init.then(send).then(crash).then(stabilise)
    .then(lookup(Guarded)).then(send).then(commit(Guarded)).then(acknowledge)
    .expect(safe and s.client == Known).then(crash.fail())
}
