// One effect, two workers. Reading and committing are separate actions.
module Snapshots {
  pure val workers = Set("Alice", "Bob")
  type Snapshot = { rev: int, ready: bool }
  pure val unread = { rev: -1, ready: false }

  var revision: int
  var winners: Set[str]
  var snapshots: str -> Snapshot

  action init = all {
    revision' = 0,
    winners' = Set(),
    snapshots' = workers.mapBy(w => unread),
  }

  // This one-shot effect is ready until someone claims it.
  val ready = winners.size() == 0

  // A losing worker can refresh. A winner retains its winning snapshot.
  action read(w: str): bool = all {
    not(winners.contains(w)),
    snapshots.get(w).rev != revision,
    snapshots' = snapshots.set(w, { rev: revision, ready: ready }),
    revision' = revision,
    winners' = winners,
  }

  type Policy = { checkRevision: bool, checkReady: bool }
  pure val neither = { checkRevision: false, checkReady: false }
  pure val occ = { checkRevision: true, checkReady: false }
  pure val domain = { checkRevision: false, checkReady: true }
  pure val both = { checkRevision: true, checkReady: true }

  // Check the decision made from the snapshot and commit in one step.
  action claim(w: str, p: Policy): bool = all {
    not(winners.contains(w)),
    snapshots.get(w).rev >= 0,
    not(p.checkReady) or snapshots.get(w).ready,
    not(p.checkRevision) or snapshots.get(w).rev == revision,
    winners' = winners.union(Set(w)),
    revision' = revision + 1,
    snapshots' = snapshots,
  }

  action compete(p: Policy): bool = {
    nondet w = workers.oneOf()
    any {
      read(w),
      claim(w, p),
      // After a win we may wait. Other enabled branches remain possible.
      all {
        not(ready),
        revision' = revision,
        winners' = winners,
        snapshots' = snapshots,
      },
    }
  }

  action naive = compete(neither)
  action revisionOnly = compete(occ)
  action readyOnly = compete(domain)
  action step = compete(both)

  val oneWinner = winners.size() <= 1
  // Project each winner to the revision it used. Sets collapse duplicates.
  val onePerRevision = winners.map(w => snapshots.get(w).rev).size() == winners.size()

  run mustReadTest = init.then(claim("Alice", neither).fail())

  run firstWriterTest = init
    .then(read("Bob"))
    .then(claim("Bob", both))
    .expect(revision == 1 and winners == Set("Bob") and snapshots.get("Alice") == unread)

  // Both workers saw Ready at revision 0.
  run staleReadTest = init
    .then(read("Alice")).then(read("Bob"))
    .then(claim("Alice", neither)).then(claim("Bob", neither))
    .expect(not(oneWinner) and not(onePerRevision))

  run staleReadyOnlyTest = init
    .then(read("Alice")).then(read("Bob"))
    .then(claim("Alice", domain)).then(claim("Bob", domain))
    .expect(not(oneWinner) and not(onePerRevision))

  run staleRevisionTest = init
    .then(read("Alice")).then(read("Bob"))
    .then(claim("Alice", occ))
    .then(claim("Bob", occ).fail())

  run staleBothTest = init
    .then(read("Bob")).then(read("Alice"))
    .then(claim("Bob", both))
    .then(claim("Alice", both).fail())

  // Bob's first read is AFTER Alice's commit. No stale write is involved.
  run freshRevisionTest = init
    .then(read("Alice")).then(claim("Alice", occ))
    .then(read("Bob")).then(claim("Bob", occ))
    .expect(not(oneWinner) and onePerRevision)

  run freshBothTest = init
    .then(read("Alice")).then(claim("Alice", both))
    .then(read("Bob")).then(claim("Bob", both).fail())

  // Refreshing replaces Bob's old decision input, including readiness.
  run refreshTest = init
    .then(read("Alice")).then(read("Bob")).then(claim("Alice", both))
    .then(read("Bob"))
    .expect(snapshots.get("Bob") == { rev: 1, ready: false }
      and snapshots.get("Alice") == { rev: 0, ready: true })

  run refreshRevisionTest = init
    .then(read("Alice")).then(read("Bob")).then(claim("Alice", occ))
    .then(read("Bob")).then(claim("Bob", occ))
    .expect(not(oneWinner) and onePerRevision)

  run refreshBothTest = init
    .then(read("Alice")).then(read("Bob")).then(claim("Alice", both))
    .then(read("Bob")).then(claim("Bob", both).fail())
}
