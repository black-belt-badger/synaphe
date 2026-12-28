// Specialize the inbox key/binding distinction to one occupied response slot.
module BoundReplay {
  import Inbox as I from "./Inbox"
  pure val original = I::approve
  pure def request(change: str): I::Message =
    if (change == "exact") original else { ...original, body: change }

  var s: { saved: str, pending: bool, input: str, reply: str,
           models: int, writes: int }
  action init = s' = { saved: "-", pending: false, input: "init",
    reply: "-", models: 0, writes: 0 }
  action record = all {
    s.saved == "-",
    s' = { ...s, saved: "A17", pending: true, input: "record",
           reply: "A17", models: s.models + 1 },
  }
  action reopen = s' = { ...s, input: "reopen", reply: "-" }
  action replay(change: str, ordinalOnly: bool, dispatchHistory: bool): bool = all {
    s.saved != "-",
    val m = request(change)
    val hit = I::matches(I::Guarded, original, m)
    val returns = hit and (ordinalOnly or m == original)
    val sends = returns and dispatchHistory
    s' = { ...s, input: change, reply: if (returns) s.saved else "conflict",
      writes: if (sends and s.writes < 2) s.writes + 1 else s.writes },
  }
  action publish = all { s.pending,
    s' = { ...s, input: "publish", reply: "-", pending: false, writes: s.writes + 1 } }
  pure val changes = Set("exact","family","context","codec","budget","action","arguments")
  action schedule(loose: bool, sends: bool): bool = {
    nondet change = changes.oneOf()
    any { record, reopen, replay(change,loose,sends), publish }
  }
  action step = schedule(false,false)
  action ordinal = schedule(true,false)
  action redispatch = schedule(false,true)
  val safe = all {
    s.models == (if (s.saved == "-") 0 else 1),
    s.writes == (if (s.saved != "-" and not(s.pending)) 1 else 0),
    s.input == "exact" implies s.reply == s.saved,
    changes.exclude(Set("exact")).contains(s.input) implies s.reply == "conflict",
  }
  run boundScheduleTest = init.then(record).then(reopen)
    .then(replay("exact",false,false)).then(replay("context",false,false))
    .then(replay("family",false,false)).then(replay("codec",false,false))
    .then(replay("budget",false,false)).then(replay("action",false,false))
    .then(replay("arguments",false,false)).then(replay("exact",false,false))
    .then(publish).then(reopen).then(replay("context",false,false))
    .then(replay("exact",false,false)).expect(safe and s.writes == 1)
  run ordinalControlTest = init.then(record).then(replay("family",true,false)).expect(not(safe))
  run changedWriteControlTest = init.then(record).then(replay("family",true,true))
    .expect(not(safe) and s.reply == "A17" and s.writes == 1 and s.models == 1)
  run authorityControlTest = init.then(record).then(replay("exact",false,true)).expect(not(safe))
}
