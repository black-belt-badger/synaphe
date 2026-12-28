// Lesson 2. One approved publication, two workers, one unreliable reply.
// Each worker can claim at most once. A successful claim is atomic.
// Both attempt slots remain live even when the workflow has moved on.
module Handoff {
  pure val workers = Set("A", "B")
  pure val intent = "publish/draft-7/rev-1"

  type State = {
    // Durable Synaphe view. A timeout ends a wait, not the external operation.
    phase: str,
    claims: int,
    // Where each attempt is: worker, request channel, reply channel, or done.
    slot: str -> str,
    // Receiver state. Synaphe cannot read these fields during claim or timeout.
    writes: int,
    receipts: Set[str],
  }

  var s: State

  action init = s' = {
    phase: "Ready", claims: 0,
    slot: Map("A" -> "Idle", "B" -> "Idle"),
    writes: 0, receipts: Set(),
  }

  // The claim checks the current phase atomically. Only a timeout authorises
  // a second attempt, and then only under an explicit retry policy.
  action claim(w: str, retry: bool): bool = all {
    s.slot.get(w) == "Idle",
    s.phase == "Ready" or (retry and s.phase == "Uncertain"),
    s' = { ...s, phase: "Waiting", claims: s.claims + 1,
           slot: s.slot.set(w, "Held") },
  }

  // These transitions deliberately do not re-check current ownership.
  // A paused worker can resume. A message on the wire can arrive late.
  action move(w: str, before: str, after: str): bool = all {
    s.slot.get(w) == before,
    s' = { ...s, slot: s.slot.set(w, after) },
  }
  action send(w: str): bool = move(w, "Held", "Request")
  action crashBeforeSend(w: str): bool = move(w, "Held", "Gone")
  action loseRequest(w: str): bool = move(w, "Request", "Gone")

  // The receiver applies the mutation and stores the receipt atomically.
  // "plain" never looks up a receipt. "attempt" changes the key on retry.
  // "stable" looks up the very same business intent on both attempts.
  action deliver(w: str, policy: str): bool = all {
    s.slot.get(w) == "Request",
    {
      val key = if (policy == "attempt") w else intent
      val seen = policy != "plain" and s.receipts.contains(key)
      s' = { ...s,
        slot: s.slot.set(w, "Ack"),
        writes: if (seen) s.writes else s.writes + 1,
        receipts: if (policy == "plain") s.receipts else s.receipts.union(Set(key)),
      }
    },
  }

  // Receiver commit, reply arrival, and recording the reply are distinct.
  action loseAck(w: str): bool = move(w, "Ack", "Gone")
  action receive(w: str): bool = move(w, "Ack", "Inbox")
  action crashBeforeRecord(w: str): bool = move(w, "Inbox", "Gone")
  action record(w: str): bool = all {
    s.slot.get(w) == "Inbox",
    s' = { ...s, phase: "Confirmed", slot: s.slot.set(w, "Gone") },
  }

  action timeout = all {
    s.phase == "Waiting",
    s' = { ...s, phase: "Uncertain" },
  }

  // An optional authoritative lookup. A miss cannot prove non-execution.
  action lookup = all {
    s.phase == "Uncertain",
    s' = { ...s, phase: if (s.receipts.contains(intent)) "Confirmed" else "Uncertain" },
  }

  // 'any' gives alternatives. A disabled action contributes no successor.
  // Stuttering is allowed. No fairness or eventual delivery is assumed.
  action schedule(retry: bool, policy: str, query: bool): bool = {
    nondet w = workers.oneOf()
    any {
      claim(w, retry), send(w), crashBeforeSend(w), loseRequest(w),
      deliver(w, policy), loseAck(w), receive(w), crashBeforeRecord(w),
      record(w), timeout, all { query, lookup }, s' = s,
    }
  }

  action once = schedule(false, "plain", false)
  action blind = schedule(true, "plain", false)
  action perAttempt = schedule(true, "attempt", false)
  action step = schedule(true, "stable", false)
  action reconcile = schedule(false, "stable", true)

  val atMostOnce = s.writes <= 1
  val honestConfirmation = s.phase != "Confirmed" or s.writes > 0
  val accounting = all {
    s.writes >= 0, s.writes <= s.claims, s.claims <= 2,
    s.claims == workers.filter(w => s.slot.get(w) != "Idle").size(),
  }
  val safe = atMostOnce and honestConfirmation and accounting
  val stableReceipt = (s.writes == 1) == s.receipts.contains(intent)
  val stableSafe = safe and stableReceipt
  val noRetrySafe = safe and s.claims <= 1
  // These conjectures are deliberately challenged in the lessons.
  val silenceMeansNoWrite = s.phase != "Uncertain" or s.writes == 0
  val notStranded = not(s.phase == "Uncertain" and
    workers.forall(w => s.slot.get(w) == "Gone"))
  val noDangerAfterConfirmation = s.phase != "Confirmed" or atMostOnce
  val localView = { phase: s.phase, claims: s.claims }

  // Named schedules. These are witnesses, independent of random sampling.
  run crashBeforeSendTest = init
    .then(claim("A", false)).then(crashBeforeSend("A")).then(timeout)
    .expect(localView == { phase: "Uncertain", claims: 1 } and s.writes == 0)

  run lostAckTest = init
    .then(claim("A", false)).then(send("A")).then(deliver("A", "plain"))
    .then(loseAck("A")).then(timeout)
    .expect(localView == { phase: "Uncertain", claims: 1 } and s.writes == 1)

  run blindRetryTest = init
    .then(claim("A", true)).then(send("A")).then(deliver("A", "plain"))
    .then(loseAck("A")).then(timeout)
    .then(claim("B", true)).then(send("B")).then(deliver("B", "plain"))
    .expect(s.writes == 2 and not(atMostOnce))

  run stableRetryTest = init
    .then(claim("A", true)).then(send("A")).then(deliver("A", "stable"))
    .then(loseAck("A")).then(timeout)
    .then(claim("B", true)).then(send("B")).then(deliver("B", "stable"))
    .expect(s.claims == 2 and s.writes == 1 and atMostOnce)

  run perAttemptTest = init
    .then(claim("A", true)).then(send("A")).then(deliver("A", "attempt"))
    .then(loseAck("A")).then(timeout)
    .then(claim("B", true)).then(send("B")).then(deliver("B", "attempt"))
    .expect(s.receipts.size() == 2 and s.writes == 2)

  run strandedTest = init
    .then(claim("A", true)).then(send("A")).then(deliver("A", "stable"))
    .then(loseAck("A")).then(timeout)
    .then(claim("B", true)).then(send("B")).then(deliver("B", "stable"))
    .then(loseAck("B")).then(timeout)
    .expect(stableSafe and not(notStranded))

  run crashBeforeRecordTest = init
    .then(claim("A", true)).then(send("A")).then(deliver("A", "stable"))
    .then(receive("A")).then(crashBeforeRecord("A")).then(timeout)
    .then(claim("B", true)).then(send("B")).then(deliver("B", "stable"))
    .then(receive("B")).then(record("B"))
    .expect(s.phase == "Confirmed" and s.claims == 2 and s.writes == 1)

  run lateWorkerTest = init
    .then(claim("A", true)).then(timeout).then(claim("B", true))
    .then(send("B")).then(deliver("B", "plain")).then(receive("B")).then(record("B"))
    .then(send("A")).then(deliver("A", "plain"))
    .expect(s.phase == "Confirmed" and s.writes == 2)

  run lateWorkerStableTest = init
    .then(claim("A", true)).then(timeout).then(claim("B", true))
    .then(send("B")).then(deliver("B", "stable")).then(receive("B")).then(record("B"))
    .then(send("A")).then(deliver("A", "stable"))
    .expect(s.phase == "Confirmed" and s.writes == 1)

  run lookupTest = init
    .then(claim("A", false)).then(send("A")).then(timeout).then(lookup)
    .expect(s.phase == "Uncertain")
    .then(deliver("A", "stable")).then(loseAck("A")).then(lookup)
    .expect(s.phase == "Confirmed" and s.writes == 1 and s.claims == 1)
}
