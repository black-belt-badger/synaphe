module RuntimeSpec (tests) where

import Control.Exception (IOException, try)
import Control.Monad (forM_, unless)
import Data.IORef
import qualified Approval as A
import qualified Authorization as Auth
import qualified Publisher as Pub
import qualified Refusal
import qualified Zombie as Z
import qualified Budget as B
import qualified FX as F
import qualified Purchasing as P
import qualified Saga as S
import qualified Simulator as Ref
import Synaphe
import Synaphe.Deterministic
import Synaphe.Runtime
import Synaphe.Runtime.Simulation (simulateTimers, simulate)

right :: Show err => Either err a -> IO a
right = either (fail . show) pure

check :: String -> Bool -> IO ()
check msg ok = unless ok (fail msg)

alice, bob :: Worker
alice = Worker "Alice"
bob = Worker "Bob"

turn :: (Eq e, Show err) => Store (Session i s e a err r) a -> Command e -> IO (Commit err r)
turn store cmd = readView store >>= right . flip simulate cmd >>= commit

-- Use a real FX reserve request with a stable key to pause one callback while
-- another worker takes over. The same test also covers a reused worker ID.
fx :: IO ()
fx = do
  (_, (s,_),_) <- right (Ref.prepare Ref.Printer)
  let order@(F.Order (F.OrderId rid) _) = S.order s
  store <- openIsolated P.purchase (RunId 31) 5 (P.Purchase (S.invoice s) rid order) >>= right
  v <- readView store
  [(k,_)] <- pure (ready (inspect v))
  p <- right (simulate v (Claim k))
  q <- right (simulate v (Claim k))
  check "proposal escaped" . null . outbox =<< readView store
  Saved (Receipt _ Continuing (Just x)) <- commit p
  Reload <- commit q
  Reload <- commit p
  [(x',Pending)] <- outbox <$> readView store
  check "wrong job" (x == x')
  Left BadDuration <- acquire store alice x 0
  first <- acquire store alice x 1 >>= right
  Left Busy <- acquire store bob x 1
  seen <- newIORef []
  let receive msg = do
        modifyIORef' seen ((deliveryKey msg,deliveryFence msg):)
        pure Accepted
  -- Pause Alice just after authorisation. Bob records success, then Alice resumes.
  LostAuthority Accepted <- dispatch first $ \old -> do
    True <- tick store 6
    False <- tick store 5
    new <- acquire store bob x 1 >>= right
    Recorded <- dispatch new $ \fresh -> do
      check "changed handoff" (deliveryKey old == deliveryKey fresh &&
        deliveryAttempt fresh == x && payload old == payload fresh &&
        deliveryFence old < deliveryFence fresh)
      receive fresh
    NotStarted <- dispatch new (const (fail "reused grant"))
    receive old
  [(oldKey,low),(newKey,high)] <- readIORef seen
  check "zombie trace" (oldKey == k && newKey == k && low < high)
  [(_,Delivered)] <- outbox <$> readView store
  Left Missing <- acquire store bob x 1
  Saved (Receipt _ Continuing Nothing) <- turn store (Reply k (S.BudgetReply (B.Receipt (S.hold s) (S.cost s) B.Held)))
  [(orderKey,_)] <- ready . inspect <$> readView store
  Saved (Receipt _ Continuing (Just xOrder)) <- turn store (Claim orderKey)
  lease <- acquire store alice xOrder 10 >>= right
  True <- tick store 7
  NotStarted <- dispatch lease (const (fail "FX order sent at exclusive deadline"))
  Left WindowClosed <- acquire store bob xOrder 1
  putStrLn "FX passed: atomic enqueue, one winner, zombie completion, expiry and send-by."

-- Publication requires a result and forbids repeats. An unused lease can be replaced. A started callback
-- which dies cannot authorise a second publication.
approval :: IO ()
approval = do
  store <- openIsolated A.workflow (RunId 7) 0 A.draft >>= right
  let request = do
        [(k,_)] <- ready . inspect <$> readView store
        Saved (Receipt _ Continuing (Just x)) <- turn store (Claim k)
        pure x
      complete event = do
        x <- request
        ticket <- acquire store alice x 1 >>= right
        Recorded <- dispatch ticket (const (pure Accepted))
        Saved (Receipt _ Continuing Nothing) <- turn store (Reply (effectId x) event)
        pure ()
  complete A.fakeModel
  [slot] <- listeners . inspect <$> readView store
  Saved (Receipt _ Continuing Nothing) <- turn store (Signal slot (A.Approved A.Owner A.example))
  Waiting (A.Authorized auth) <- status . inspect <$> readView store
  x <- request
  initial <- acquire store alice x 1 >>= right
  True <- tick store 1
  replacement <- acquire store alice x 1 >>= right
  NotStarted <- dispatch initial (const (fail "expired same-name lease"))
  crashed <- try (dispatch replacement (const (ioError (userError "lost callback"))))
    :: IO (Either IOException Outcome)
  case crashed of Left _ -> pure (); Right _ -> fail "callback did not run"
  True <- tick store 2
  Left NeedsReview <- acquire store bob x 1
  crashedView <- readView store
  Left ExecutionPossible <- pure (simulate crashedView (Cancel (effectId x)))
  check "crash forgot dispatch time" (map fst (timers (inspect crashedView)) == [4])
  Left RetryForbidden <- simulate <$> readView store <*> pure (Retry x)
  True <- tick store 4
  [(_,timer)] <- timers . inspect <$> readView store
  Saved (Receipt _ Continuing Nothing) <- turn store (Fire timer)
  view <- readView store
  check "lost review path" (null (outbox view) && status (inspect view) == Waiting (A.Investigating A.example 1))
  (_,proof) <- right (Pub.publish 4 auth Pub.empty)
  Saved (Receipt _ (Completed A.Done) Nothing) <- turn store (Reply (effectId x) (A.Reported proof))
  check "missed late evidence" . (== Finished A.Done) . status . inspect =<< readView store
  putStrLn "Approval passed: unused takeover, crash after start, review and late evidence."

-- Exercise the boundary between transport redelivery and workflow Retry.
generation :: IO ()
generation = do
  let l = Label "x"
      wf :: Workflow () () Bool String String ()
      wf = Workflow (Definition "generation" 1)
        (\_ () -> Right (Await () [send l (Policy MustResolve SameOperationKey) "payload"]))
        (\_ _ _ -> Right (Complete ())) noSettlement (const (Policy MayDetach SameOperationKey))
      k = EffectId (RunId 9) l
  store <- openIsolated wf (RunId 9) 0 () >>= right
  stale <- readView store >>= right . flip simulate (Claim k)
  True <- tick store 1
  Reload <- commit stale
  Saved (Receipt _ Continuing (Just x)) <- turn store (Claim k)
  expired <- acquire store alice x 1 >>= right
  LostAuthority Accepted <- dispatch expired $ \_ -> do
    True <- tick store 2
    pure Accepted
  current <- acquire store alice x 1 >>= right
  Unconfirmed Unknown <- dispatch current (const (pure Unknown))
  True <- tick store 3
  next <- acquire store bob x 3 >>= right
  LostAuthority Accepted <- dispatch next $ \m -> do
    Saved (Receipt _ Continuing (Just y)) <- turn store (Retry x)
    check "attempt mixup" (attemptNumber y == 2 && deliveryAttempt m == x && effectId y == deliveryKey m)
    Left Missing <- acquire store alice x 1
    lastLease <- acquire store alice y 1 >>= right
    Recorded <- dispatch lastLease $ \m' -> do
      check "token reset" (deliveryFence m' > deliveryFence m && deliveryKey m' == deliveryKey m)
      pure Accepted
    pure Accepted
  putStrLn "Generation passed: expiry without takeover, fresh retry, stable key, monotone fence."

receiverMatrix :: IO ()
receiverMatrix = do
  forM_ [Z.NewFirst, Z.OldFirst] $ \arrival ->
    forM_ [Z.Plain, Z.FenceOnly, Z.KeyOnly, Z.Both] $ \p -> do
      let rejected = arrival == Z.NewFirst && p `elem` [Z.FenceOnly,Z.Both]
          expectedAck = if rejected then ReceiverRefused else Accepted
          expectedWrites = if p == Z.Plain || (p == Z.FenceOnly && arrival == Z.OldFirst) then 2 else 1
      actual <- Z.replay p arrival
      check (show (arrival,p,actual)) (actual == (LostAuthority expectedAck,expectedWrites))
  putStrLn "Receiver matrix passed: four receiver contracts in both arrival orders."

refusal :: IO ()
refusal = do
  forM_ [minBound..maxBound] $ \schedule -> do
    actual <- Refusal.replay schedule
    let expected = if schedule `elem` [Refusal.RefuseFirst,Refusal.LostRefusal]
          then (A.ExecutionExcluded,0,LostAuthority ReceiverRefused)
          else (A.Done,1,LostAuthority Accepted)
    check (show (schedule,actual)) (actual == expected)
  (ledger,proof) <- right (Pub.refuseOrReport A.example Pub.empty)
  let grant p = right (Auth.authorize 0 5 A.Owner p p)
  other <- grant (A.Proposal 42 1 "publish" ["other"])
  Left Pub.DifferentIntent <- pure (Pub.publish 1 other ledger)
  (same,again) <- right (Pub.refuseOrReport A.example ledger)
  check "refusal drift" (same == ledger && proof == again && Pub.writes same == 0)
  nextGrant <- grant (A.Proposal 42 2 "publish" ["draft-8"])
  (another,newProof) <- right (Pub.publish 1 nextGrant ledger)
  check "refusal crossed keys" (Pub.writes another == 1 && Pub.decision newProof == Pub.Published)
  putStrLn "Refusal passed: both winners, missing evidence, lost responses and key binding."

overdue :: IO ()
overdue = do
  let startModel = do
        store <- openIsolated A.workflow (RunId 7) 0 A.draft >>= right
        [(key,_)] <- ready . inspect <$> readView store
        Saved (Receipt _ Continuing (Just model)) <- turn store (Claim key)
        grant <- acquire store alice model 1 >>= right
        Recorded <- dispatch grant (const (pure Accepted))
        pure (store,key)
  (lost,_) <- startModel
  True <- tick lost 100
  Right [Receipt 3 (Completed A.ModelUnavailable) Nothing] <- simulateTimers lost
  Finished A.ModelUnavailable <- status . inspect <$> readView lost
  (store,k) <- startModel
  Saved (Receipt _ Continuing Nothing) <- turn store (Reply k A.fakeModel)
  [(human,_)] <- ready . inspect <$> readView store
  Saved (Receipt _ Continuing (Just x)) <- turn store (Claim human)
  grant <- acquire store alice x 10 >>= right
  True <- tick store 6
  NotStarted <- dispatch grant (const (fail "late prompt"))
  [slot] <- listeners . inspect <$> readView store
  Left (TimerOverdue _) <- simulate <$> readView store <*> pure (Signal slot (A.Approved A.Owner A.example))
  Right [Receipt 5 (Completed A.ExpiredApproval) Nothing] <- simulateTimers store
  Right [] <- simulateTimers store
  v <- readView store
  Finished A.ExpiredApproval <- pure (status (inspect v))
  check "store rewound" (observedAt v == 6 && now (inspect v) == 5 && null (outbox v))

  (_, (s,_),_) <- right (Ref.prepare Ref.Printer)
  let order@(F.Order (F.OrderId rid) _) = S.order s
  fxStore <- openIsolated P.purchase (RunId 31) 5 (P.Purchase (S.invoice s) rid order) >>= right
  [(reserve,_)] <- ready . inspect <$> readView fxStore
  Saved (Receipt _ Continuing (Just attempt)) <- turn fxStore (Claim reserve)
  lease <- acquire fxStore bob attempt 2 >>= right
  Recorded <- dispatch lease (const (pure Accepted))
  Saved (Receipt _ Continuing Nothing) <- turn fxStore (Reply reserve (S.BudgetReply (B.Receipt (S.hold s) (S.cost s) B.Held)))
  True <- tick fxStore 8
  Right [Receipt 4 Continuing Nothing] <- simulateTimers fxStore
  fxView <- readView fxStore
  [(_,S.Change (B.Release hold))] <- pure (ready (inspect fxView))
  check "wrong FX expiry" (hold == S.hold s && observedAt fxView == 8 && now (inspect fxView) == 7)
  let alarm = Label "first"
      wf :: Workflow () () Bool () String ()
      wf = Workflow (Definition "cascade" 1)
        (\_ () -> Right (Await () [After alarm 2]))
        (\_ _ cause -> case cause of
          Alarm a | a == alarm -> Right (Await () [After (Label "second") 3])
          _ -> Right (Complete ())) noSettlement (const (Policy MayDetach SameOperationKey))
  timersStore <- openIsolated wf (RunId 91) 0 () >>= right
  True <- tick timersStore 2
  Right [] <- simulateTimers timersStore
  True <- tick timersStore 10
  Right [Receipt 1 Continuing Nothing,Receipt 2 (Completed ()) Nothing] <- simulateTimers timersStore
  cascaded <- inspect <$> readView timersStore
  check "incorrect timer origin" (now cascaded == 5 && status cascaded == Finished ())
  putStrLn "Catch-up passed: FX expiry, late prompt, silent model, equal tick and cascading timers."

tests :: IO ()
tests = fx >> approval >> generation >> receiverMatrix >> refusal >> overdue
