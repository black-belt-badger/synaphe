// One bounded authenticated input stream. All envelopes below are allowed
// at ingress. Authorization of the business action is a separate decision.
module Inbox {
  type Key = { tenant: str, source: str, id: int }
  type Message = { key: Key, runId: int, slot: int, body: str }
  type Result = Fresh | Pending | Recorded | Conflict
  type Policy = BareId | ByPayload | IgnoreBinding | EarlyAck | Guarded

  pure val k = { tenant: "shop", source: "owner", id: 7 }
  pure val approve = { key: k, runId: 42, slot: 1, body: "approve" }
  pure val deny = { ...approve, body: "deny" }
  pure val reroute = { ...approve, slot: 2 }
  pure val otherRun = { ...approve, runId: 43 }
  pure val otherSender = { ...approve, key: { ...k, source: "delegate" } }
  pure val otherTenant = { ...approve, key: { ...k, tenant: "press" } }
  pure val newId = { ...approve, key: { ...k, id: 8 } }
  pure val messages = Set(approve, deny, reroute, otherRun, otherSender, otherTenant, newId)

  type State = {
    rows: Set[Message], done: Set[Message], volatile: Set[Message],
    reply: Result,
    // Observers used only for checking. Never consulted by the implementation.
    promised: Set[Message], wrongReply: bool,
  }
  var s: State
  action init = s' = { rows: Set(), done: Set(), volatile: Set(),
    reply: Pending, promised: Set(), wrongReply: false }

  pure def matches(p: Policy, a: Message, b: Message): bool =
    if (p == BareId) a.key.id == b.key.id
    else if (p == ByPayload) a.body == b.body and a.runId == b.runId and a.slot == b.slot
    else a.key == b.key

  // The key locates an existing binding. Target and payload determine whether
  // reusing that key is a retry or a conflict. An exact retry is read-only.
  action submit(m: Message, p: Policy): bool = {
    val known = s.rows.union(s.volatile)
    val hit = known.exists(r => matches(p, r, m))
    val answer = if (not(hit)) Fresh
      else if (p != IgnoreBinding and not(known.contains(m))) Conflict
      else if (s.done.contains(m)) Recorded else Pending
    val expected = if (s.done.contains(m)) Recorded
      else if (s.promised.contains(m)) Pending
      else if (s.promised.exists(r => r.key == m.key)) Conflict else Fresh
    val added = if (answer == Fresh) Set(m) else Set()
    s' = { ...s, reply: answer,
      rows: if (p == EarlyAck) s.rows else s.rows.union(added),
      volatile: if (p == EarlyAck) s.volatile.union(added) else s.volatile,
      promised: s.promised.union(added), wrongReply: s.wrongReply or answer != expected }
  }
  action flush = all {
    s.volatile.size() > 0,
    s' = { ...s, rows: s.rows.union(s.volatile), volatile: Set() },
  }
  action crash = s' = { ...s, volatile: Set() }
  action consume(m: Message): bool = all {
    s.rows.contains(m), not(s.done.contains(m)),
    s' = { ...s, done: s.done.union(Set(m)) },
  }
  action schedule(p: Policy): bool = {
    nondet m = messages.oneOf()
    any { submit(m,p), consume(m), flush, crash, s' = s }
  }
  action bare = schedule(BareId)
  action payloadOnly = schedule(ByPayload)
  action unbound = schedule(IgnoreBinding)
  action early = schedule(EarlyAck)
  action step = schedule(Guarded)

  val classified = not(s.wrongReply)
  val noLoss = s.promised.subseteq(s.rows.union(s.volatile))
  val safe = all {
    classified, s.promised == s.rows, s.done.subseteq(s.rows),
    s.rows.forall(a => s.rows.forall(b => a.key != b.key or a == b)),
  }

  run inboxRetryTest = init.then(submit(approve,Guarded)).expect(s.reply == Fresh)
    .then(crash).then(submit(approve,Guarded)).expect(s.reply == Pending)
    .then(consume(approve)).then(crash).then(submit(approve,Guarded))
    .expect(safe and s.reply == Recorded and s.rows.size() == 1)
  run inboxConflictTest = init.then(submit(approve,Guarded)).then(submit(deny,Guarded))
    .expect(s.reply == Conflict).then(consume(approve)).then(submit(reroute,Guarded))
    .expect(s.reply == Conflict).then(submit(otherRun,Guarded))
    .expect(safe and s.reply == Conflict and s.rows == Set(approve))
  run inboxScopeTest = init.then(submit(approve,Guarded)).then(submit(otherTenant,Guarded))
    .then(submit(otherSender,Guarded)).then(submit(newId,Guarded))
    .expect(safe and s.rows.size() == 4)
  run inboxOnceTest = init.then(submit(approve,Guarded)).then(consume(approve))
    .then(consume(approve).fail())
  run inboxBareTest = init.then(submit(approve,BareId)).then(submit(otherSender,BareId))
    .expect(not(classified))
  run inboxPayloadTest = init.then(submit(approve,ByPayload)).then(submit(newId,ByPayload))
    .expect(not(classified))
  run inboxBindingTest = init.then(submit(approve,IgnoreBinding)).then(submit(reroute,IgnoreBinding))
    .expect(not(classified))
  run inboxEarlyTest = init.then(submit(approve,EarlyAck)).then(crash).expect(not(noLoss))
  run inboxFlushTest = init.then(submit(approve,EarlyAck)).then(flush).then(crash)
    .expect(noLoss and s.rows == Set(approve))
}
