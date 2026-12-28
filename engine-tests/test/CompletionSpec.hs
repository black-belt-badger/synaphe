module CompletionSpec (tests) where

import Control.Monad (forM_, unless)
import qualified Approval as A
import qualified Cancellation as C
import qualified Publisher as Pub
import qualified Review
import StartDemo (right)
import Synaphe
import Synaphe.Deterministic
import Synaphe.Runtime
import Synaphe.Runtime.Simulation (simulateTimers, simulate, simulateAcquire)

check :: String -> Bool -> IO ()
check msg ok = unless ok (fail msg)

write, stop, sibling :: Label
write = Label "publication"
stop = Label "stop"
sibling = Label "sibling"

type Example = Workflow () () Bool () String Bool
type Choice = Decision () Bool () Bool

fixture :: Policy -> Choice -> Example
fixture policy decision = Workflow (Definition "optional-publication" 2)
  (\_ () -> Right (Await () [send write policy (),After stop 1,Listen sibling]))
  (\_ _ _ -> Right decision) noSettlement (const (Policy MayDetach SameOperationKey))

data Stage = InQueue | Reserved | Authorized deriving (Eq,Show)

-- The same alarm must mean the same thing on both sides of claim.
completion :: Policy -> Stage -> Bool -> IO ()
completion policy stage explicit = do
  let wf = fixture policy (if explicit then Finish True [WithdrawUnstarted write] else Complete True)
      expected = if explicit then Completed True else DefinitionFault (InvalidDecision (Unresolved write))
      n = if stage == InQueue then 1 else 2
  store <- openIsolated wf (RunId 1) 0 () >>= right
  [(k,_)] <- ready . inspect <$> readView store
  grant <- case stage of
    InQueue -> pure Nothing
    _ -> do
      Saved (Receipt 1 Continuing (Just x)) <- C.turn store (Claim k)
      if stage == Reserved then pure Nothing
      else Just <$> (acquire store (Worker "Alice") x 5 >>= right)
  True <- tick store 1
  [(_,alarm)] <- timers . inspect <$> readView store
  candidate <- readView store >>= right . flip simulate (Fire alarm)
  result <- commit candidate
  check (show (policy,stage,explicit,result)) (result == Saved (Receipt n expected Nothing))
  Reload <- commit candidate
  forM_ grant $ \lease -> do
    NotStarted <- dispatch lease (const (fail "terminal callback ran"))
    pure ()
  v <- readView store
  let run = inspect v
  check "wrong terminal disposition" (dispositionOf run == expected && revision run == n)
  if explicit then check "non-atomic withdrawal" (null (outbox v) &&
      lookup k (lifecycle run) == Just Withdrawn && null (listeners run))
    else check "fault fabricated withdrawal" (notElem Withdrawn (map snd (lifecycle run)))
  saved <- right (restore wf (journal v))
  check "completion replay" (snapshot saved == run)

-- A failed batch consumes the triggering event and records the definition
-- fault. No prefix of the requested changes can survive.
invalid :: Choice -> Violation -> IO ()
invalid decision reason = do
  let wf = fixture (Policy MustResolve NoRepeat) decision
  store <- openIsolated wf (RunId 2) 0 () >>= right
  True <- tick store 2
  Right [Receipt 1 (DefinitionFault (InvalidDecision actual)) Nothing] <- simulateTimers store
  v <- readView store
  let phases = lifecycle (inspect v)
  check "cleanup partly applied" (reason == actual &&
    lookup (EffectId (RunId 2) write) phases == Just Queued &&
    lookup (EffectId (RunId 2) sibling) phases == Just Listening)
  saved <- right (restore wf (journal v))
  check "invalid batch replay" (snapshot saved == inspect v)

-- Exposed writes remain obligations even with a fresh retry waiting.
started :: Bool -> IO ()
started retrying = do
  let wf = fixture (Policy MustResolve SameOperationKey) (Finish True [WithdrawUnstarted write])
  store <- openIsolated wf (RunId 3) 0 () >>= right
  [(k,_)] <- ready . inspect <$> readView store
  Saved (Receipt 1 Continuing (Just x)) <- C.turn store (Claim k)
  lease <- simulateAcquire store (Worker "A") x 5 >>= right
  True <- tick store 1
  [(_,alarm)] <- timers . inspect <$> readView store
  stale <- readView store >>= right . flip simulate (Fire alarm)
  Recorded <- dispatch lease (const (pure Accepted))
  Reload <- commit stale
  Left ExecutionPossible <- simulate <$> readView store <*> pure (Cancel k)
  if retrying then do
    Saved (Receipt 3 Continuing (Just _)) <- C.turn store (Retry x)
    pure ()
  else pure ()
  Saved (Receipt _ (DefinitionFault (InvalidDecision (CannotWithdraw l))) Nothing) <-
    C.turn store (Fire alarm)
  v <- readView store
  check "forgot original exposure" (l == write && inFlight (inspect v) == [(x,())])

-- One signal retires siblings and starts new work. The original receipt
-- must stay Continuing even if inspected only after a later completion.
receipts :: IO ()
receipts = do
  let wf = (fixture (Policy MustResolve NoRepeat) (Complete True)) { react = \_ _ cause -> case cause of
        Signalled _ True -> Right (Await ()
          [Clean (WithdrawUnstarted write), Clean (Disarm stop), Listen (Label "second")])
        Signalled _ False -> Right (Complete False)
        _ -> Left "unexpected" }
  store <- openIsolated wf (RunId 4) 0 () >>= right
  [(key,_)] <- ready . inspect <$> readView store
  Saved (Receipt 1 Continuing (Just x)) <- C.turn store (Claim key)
  grant <- acquire store (Worker "A") x 3 >>= right
  [first] <- listeners . inspect <$> readView store
  Saved r1 <- C.turn store (Signal first True)
  NotStarted <- dispatch grant (const (fail "withdrawn sibling dispatched"))
  middle <- readView store
  [second] <- pure (listeners (inspect middle))
  check "stale siblings" (null (timers (inspect middle)) && null (outbox middle))
  Saved r2 <- C.turn store (Signal second False)
  check "receipt followed the mutable store" (r1 == Receipt 2 Continuing Nothing &&
    r2 == Receipt 3 (Completed False) Nothing)
  Left Duplicate <- simulate <$> readView store <*> pure (Signal second False)
  pure ()

-- Preserve the review's broken author decision. The unchanged action
-- validator must refuse an empty lookup or a proof for another publication.
evidence :: IO ()
evidence = do
  (tool,running) <- right Review.approved
  [(_,timer)] <- pure (timers (snapshot running))
  auth <- right (Review.toolGrant running)
  (_,foreignProof) <- right (Pub.refuseOrReport (A.Proposal 42 2 "publish" ["draft-8"]) Pub.empty)
  (_,proof) <- right (Pub.publish 7 auth Pub.empty)
  let tryWith event = do
        let wf = A.workflow { react = \t s c -> case c of
              TimedOut k _ -> Right (Finish A.ExecutionExcluded [Settle k event])
              _ -> react A.workflow t s c }
        before <- right (restore wf (history running))
        (after,Nothing) <- right (advance before (At 9 (Fire timer)))
        let expected = DefinitionFault (InvalidDecision (InvalidEvidence (Label "tool")))
        check "unverified proof resolved a tool" (dispositionOf (snapshot after) == expected &&
          lookup (effectId tool) (lifecycle (snapshot after)) == Just (Uncertain tool))
        _ <- right (restore wf (history after))
        Left (Diverged 9) <- pure (restore (wf { settles = \_ _ -> True }) (history after))
        pure ()
  tryWith (A.Investigated A.Owner (Pub.NoRecordYet A.example))
  tryWith (A.Reported foreignProof)
  check "valid proof refused" (settles A.workflow (A.RunTool auth) (A.Reported proof))

tests :: IO ()
tests = do
  forM_ [(Policy MustResolve NoRepeat),(Policy MustResolve SameOperationKey)] $ \policy ->
    forM_ [InQueue,Reserved,Authorized] $ \stage ->
      forM_ [False,True] (completion policy stage)
  let missing = Label "typo"
  invalid (Finish True [StopListening sibling,WithdrawUnstarted write,WithdrawUnstarted missing])
    (CannotWithdraw missing)
  invalid (Finish True [Detach write]) (WrongCleanup write)
  invalid (Finish True [Disarm sibling]) (WrongCleanup sibling)
  invalid (Finish True [Settle write True]) (CannotSettle write)
  invalid (Await () [Clean (StopListening sibling),Clean (WithdrawUnstarted missing)])
    (CannotWithdraw missing)
  mapM_ started [False,True]
  receipts
  evidence
  putStrLn "Completion passed: 12 schedules, atomic cleanup, stale grants, receipts, evidence and replay drift."
