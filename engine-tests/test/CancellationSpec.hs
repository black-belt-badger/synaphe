module CancellationSpec (tests) where

import Control.Monad (forM_, replicateM_, unless)
import Data.IORef
import qualified Approval as A
import qualified Budget as B
import qualified Cancellation as C
import qualified FX as F
import qualified Purchasing as P
import qualified Saga as S
import qualified Simulator as Ref
import StartDemo (right,shop,perform)
import StartSpec (race)
import Synaphe
import Synaphe.Deterministic
import Synaphe.Runtime
import Synaphe.Runtime.Simulation (simulateTimers, simulate)

check :: String -> Bool -> IO ()
check msg ok = unless ok (fail msg)

-- Both orderings are forced by the demo. This additionally races real threads.
concurrent :: IO ()
concurrent = do
  store <- C.approved
  [(k,_)] <- ready . inspect <$> readView store
  Saved (Receipt _ Continuing (Just x)) <- C.turn store (Claim k)
  lease <- acquire store (Worker "Alice") x 5 >>= right
  proposal <- readView store >>= right . flip simulate (Cancel k)
  calls <- newIORef (0 :: Int)
  let invoke _ = modifyIORef' calls (+1) >> pure Accepted
  results <- race [Left <$> commit proposal,Right <$> dispatch lease invoke]
  count <- readIORef calls
  view <- readView store
  let run = inspect view
  case results of
    [Left (Saved (Receipt 6 (Completed A.WithdrawnBeforeStart) Nothing)),Right NotStarted] ->
      check "cancel winner leaked work" (count == 0 && null (outbox view) &&
        status run == Finished A.WithdrawnBeforeStart && lookup k (lifecycle run) == Just Withdrawn)
    [Left Reload,Right Recorded] ->
      check "lost dispatch start" (count == 1 && outbox view == [(x,Delivered)] &&
        lookup k (lifecycle run) == Just (PossibleExecution x (Just 3)))
    _ -> fail ("impossible race " ++ show results)

-- A leased call which never began is still subject to the original cutoff.
expiry :: IO ()
expiry = do
  (_,(s,_),_) <- right (Ref.prepare Ref.Printer)
  let order@(F.Order (F.OrderId req) _) = S.order s
  registry <- shop
  Created _ store <- startOrLoad registry 5 (P.Purchase (S.invoice s) req order) >>= right
  [(reserve,_)] <- ready . inspect <$> readView store
  Left (Rejected S.WrongMessage) <- simulate <$> readView store <*> pure (Cancel reserve)
  perform store (const (pure (S.BudgetReply (B.Receipt (S.hold s) (S.cost s) B.Held))))
  [(orderKey,_)] <- ready . inspect <$> readView store
  Saved (Receipt _ Continuing (Just x)) <- C.turn store (Claim orderKey)
  grant <- acquire store (Worker "Alice") x 20 >>= right
  before <- readView store
  check "claim swallowed quote cutoff" (map fst (timers (inspect before)) == [7])
  True <- tick store 8
  Right [Receipt _ Continuing Nothing] <- simulateTimers store
  NotStarted <- dispatch grant (const (fail "expired order ran"))
  after <- readView store
  check "never-started expiry must release" (lookup orderKey (lifecycle (inspect after)) == Just Unsent &&
    null (outbox after) && map snd (ready (inspect after)) == [S.Change (B.Release (S.hold s))])

-- Attempt two must never hide the first callback. Time out the first attempt,
-- then test late evidence before retry dispatch, after cutoff, and after start.
retryRisk :: Int -> IO ()
retryRisk mode = do
  let k = EffectId (RunId 20) (Label "write")
      wf :: Workflow () () Bool () String ()
      wf = Workflow (Definition "retry" 1)
        (\_ () -> Right (Await () [Request (label k) (Policy MustResolve SameOperationKey) () (Before 10) (Within 2)]))
        (\_ _ cause -> case cause of
          TimedOut {} -> Right (Await () [])
          RetryExpired {} -> Right (Await () [])
          Answer {} -> Right (Complete ())
          _ -> Left "unexpected cancellation or expiry") noSettlement (const (Policy MayDetach SameOperationKey))
  store <- openIsolated wf (RunId 20) 0 () >>= right
  Saved (Receipt _ Continuing (Just x)) <- C.turn store (Claim k)
  aliceGrant <- acquire store (Worker "Alice") x 1 >>= right
  True <- tick store 1
  bobGrant <- acquire store (Worker "Bob") x 1 >>= right
  NotStarted <- dispatch aliceGrant (const (fail "expired grant ran"))
  Unconfirmed Unknown <- dispatch bobGrant (const (pure Unknown))
  True <- tick store 2
  takeover <- acquire store (Worker "Carol") x 3 >>= right
  Left ExecutionPossible <- simulate <$> readView store <*> pure (Cancel k)
  Unconfirmed Unknown <- dispatch takeover (const (pure Unknown))
  v <- readView store
  check "takeover restarted reply clock" (map fst (timers (inspect v)) == [3])
  True <- tick store 4
  Right [Receipt _ Continuing Nothing] <- simulateTimers store
  Saved (Receipt _ Continuing (Just y)) <- C.turn store (Retry x)
  retry <- acquire store (Worker "Bob") y 20 >>= right
  view <- readView store
  Left ExecutionPossible <- pure (simulate view (Cancel k))
  check "attempts conflated" (inFlight (inspect view) == [(x,())] &&
    pendingDispatch (inspect view) == [(y,())] && map fst (timers (inspect view)) == [10])
  case mode of
    0 -> pure ()
    1 -> do
      True <- tick store 11
      Right [Receipt _ Continuing Nothing] <- simulateTimers store
      uncertain <- readView store
      check "retry expiry proved non-execution" (lookup k (lifecycle (inspect uncertain)) == Just (Uncertain x))
      Left ExecutionPossible <- pure (simulate uncertain (Cancel k))
      pure ()
    _ -> do
      True <- tick store 6
      Recorded <- dispatch retry (const (pure Accepted))
      started <- readView store
      check "incorrect retry deadline" (map fst (timers (inspect started)) == [8])
      Left ExecutionPossible <- pure (simulate started (Cancel k))
      pure ()
  Saved (Receipt _ (Completed ()) Nothing) <- C.turn store (Reply k True)
  NotStarted <- dispatch retry (const (fail "retired retry ran"))
  final <- readView store
  Finished () <- pure (status (inspect final))
  replayed <- right (restore wf (journal final))
  check "replay lost prior risk" (snapshot replayed == inspect final && null (outbox final))

tests :: IO ()
tests = do
  forM_ [minBound..maxBound] $ \schedule -> do
    purchase <- C.fx schedule
    publication <- C.ai schedule
    let expected = case schedule of
          C.DispatchWins -> ((S.Purchased,1,110300,89700),(A.Done,1))
          _ -> ((S.Returned,0,0,200000),(A.WithdrawnBeforeStart,0))
    check ("unexpected outcome " ++ show schedule) ((purchase,publication) == expected)
  expiry
  mapM_ retryRisk [0,1,2]
  replicateM_ 100 concurrent
  putStrLn "Cancellation passed: FX and AI, leased expiry, prior attempts, replay and 100 concurrent races."
