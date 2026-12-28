module BusySpec (tests) where

import Control.Exception (ErrorCall, evaluate, try)
import Control.Monad (forM_, unless, void)
import Data.Either (rights)
import qualified Approval as A
import qualified Budget as B
import Data.IORef
import qualified Saga as S
import BusyDemo (authorized, key, noise, schedule)
import qualified InboxDemo as D
import StartDemo (right, editor, shop, orderInputs)
import StartSpec (race)
import Synaphe
import Synaphe.Deterministic
import Synaphe.Runtime
import qualified Synaphe.Runtime.Simulation as Sim

check :: Bool -> IO ()
check ok = unless ok (fail "busy inbox regression")

compete :: IO ()
compete = do
  (s,slot,k) <- authorized
  let append n = admit s (key n) (noise slot)
  Fresh _ <- append "0"
  -- Rejected entries advance the head without advancing the workflow revision.
  -- Both workers read that same revision, then another message always arrives.
  forM_ [1..100::Int] $ \n -> do
    Just (a,alice) <- readView s >>= right . nextTurn
    Just (b,bob) <- readView s >>= right . nextTurn
    Fresh _ <- append (show n)
    replies <- race [commit alice,commit bob]
    check (a == b && a == Message (key (show (n-1))) &&
           Reload `elem` replies && Skipped Duplicate `elem` replies)
  Right _ <- requestDispatch s KeepOpen k 1
  Fresh _ <- append "behind"
  Left TurnPending <- pure . flip propose (Claim k) =<< readView s
  Advanced _ (Left Duplicate) <- driveOne s
  v <- readView s
  proposal <- right (propose v (Claim k))
  Fresh _ <- append "behind-claim"
  Saved (Receipt _ _ (Just x)) <- commit proposal
  workers <- race [acquire s (Worker name) x 3 | name <- ["Alice","Bob"]]
  [lease] <- pure (rights workers)
  [Busy] <- pure [err | Left err <- workers]
  Fresh _ <- append "behind-lease"
  starts <- race (replicate 2 (dispatch lease (const (pure Accepted))))
  check (Recorded `elem` starts && NotStarted `elem` starts)
  Nothing <- opportunity <$> readView s
  MessagePending _ <- readMessage s (key "behind")
  Advanced (Message next) (Left Duplicate) <- driveOne s
  check (next == key "behind")

-- This is the contract change. The sender knows its cancellation was
-- admitted, but it is behind an already ordered dispatch opportunity.
laterCancellation :: IO ()
laterCancellation = do
  (s,_,k) <- authorized
  Right _ <- requestDispatch s KeepOpen k 1
  let cancel = admit s (key "stop") (CancelRequest k)
  Fresh pos <- cancel
  Saved (Receipt _ _ (Just x)) <- D.control s (Claim k)
  lease <- acquire s (Worker "Alice") x 1 >>= right
  Recorded <- dispatch lease (const (pure Accepted))
  Advanced _ (Left ExecutionPossible) <- driveOne s
  Processed same (Left ExecutionPossible) <- cancel
  check (pos == same)
  Left RetryForbidden <- pure . flip propose (Retry x) =<< readView s
  (other,slot,target) <- authorized
  Right _ <- requestDispatch other PauseFresh target 2
  Saved (Receipt _ _ (Just y)) <- D.control other (Claim target)
  held <- acquire other (Worker "Bob") y 1 >>= right
  TryLater <- admit other (key "deferred") (noise slot)
  Recorded <- dispatch held $ \_ -> do
    Fresh _ <- admit other (key "deferred") (noise slot)
    pure Accepted
  pure ()

backpressure :: IO ()
backpressure = do
  (s,slot,k) <- authorized
  let sendCopy = admit s (key "fresh") (noise slot)
  Left BadDuration <- requestDispatch s KeepOpen k 2
  Right _ <- requestDispatch s PauseFresh k 2
  TryLater <- sendCopy
  NotObserved <- readMessage s (key "fresh")
  Processed _ _ <- admit s D.decisionKey (noise slot)
  True <- tick s 2
  Fresh (Position 2 _) <- sendCopy
  Advanced _ (Left Duplicate) <- driveOne s
  Right _ <- requestDispatch s KeepOpen k 1
  Saved (Receipt _ _ (Just x)) <- D.control s (Claim k)
  lease <- acquire s (Worker "Alice") x 10 >>= right
  Fresh _ <- admit s (key "late") (CancelRequest k)
  True <- tick s 3
  Nothing <- opportunity <$> readView s
  NotStarted <- dispatch lease (const (fail "backdated a start"))
  Advanced _ (Right (Receipt _ (Completed A.WithdrawnBeforeStart) _)) <- driveOne s
  (other,_,tool) <- authorized
  Right _ <- requestDispatch other PauseFresh tool 8
  Saved (Receipt _ _ (Just attempt)) <- D.control other (Claim tool)
  held <- acquire other (Worker "Bob") attempt 10 >>= right
  True <- tick other 5
  Left WindowClosed <- Sim.simulateAcquire other (Worker "legacy") attempt 3
  NotStarted <- dispatch held (const (fail "expired grant ran"))
  Advanced (Due _) (Right (Receipt _ (Completed A.AuthorizationExpired) _)) <- driveOne other
  Nothing <- opportunity <$> readView other
  Fresh _ <- admit other (key "now") (CancelRequest tool)
  pure ()

observation :: IO ()
observation = do
  directory <- editor
  Created rid s <- startOrLoad directory 0 A.draft >>= right
  let slot = EffectId rid A.decisionSlot
      decide = admitSignal s (key "decision") slot (A.Approved A.Owner A.example)
      modelKey = key "model"
  void (D.deliver s modelKey (const (pure A.fakeModel)))
  Loaded _ reopened <- startOrLoad directory 0 A.draft >>= right
  MessagePending _ <- readMessage reopened modelKey
  ListenerClosed <- decide
  NotObserved <- readMessage s (key "decision")
  Advanced _ (Right _) <- driveOne reopened
  view <- readView s
  ((_,timer):_) <- pure (timers (inspect view))
  TimerScheduled 5 <- readTimer s timer
  Fresh _ <- admit s (key "bad") (SignalTo slot A.fakeModel)
  Fresh _ <- decide
  BudgetExhausted <- driveUntil s 1 (Message (key "decision"))
  Settled _ (Left (Rejected A.Unexpected)) <- readMessage s (key "bad")
  MessagePending _ <- readMessage s (key "decision")
  before <- readView s
  check (journal before == journal view)
  True <- tick s 6
  TimerScheduled 5 <- readTimer s timer
  Reached (Right receipt) <- driveUntil s 1 (Message (key "decision"))
  Superseded <- readTimer s timer
  Processed _ (Right same) <- decide
  check (receipt == same)
  Created _ second <- startOrLoad directory 0 (A.Publication 43 1 "draft-8") >>= right
  let faulty = SignalTo slot (A.Approved A.Owner (error "comparison failed"))
      caught :: IO a -> IO (Either ErrorCall ())
      caught = try . void
  Left _ <- caught (admit s (key "decision") faulty)
  _ <- readView second >>= evaluate . revision . inspect
  Settled _ (Right saved) <- readMessage s (key "decision")
  check (saved == same)

uncertainty :: IO ()
uncertainty = do
  (_,s,slot@(EffectId rid _)) <- D.review
  let k = key "head"
      ref = Checkpoint rid (Message k)
  Fresh _ <- admit s k (noise slot)
  Fresh _ <- admit s (key "later") (noise slot)
  Aborted a <- driveOneWith (const (pure DefinitelyAborted)) s
  Paused b <- driveOneWith (const (pure InDoubt)) s
  MessagePending _ <- readMessage s k
  Paused c <- driveOneWith (\write -> write >> pure InDoubt) s
  Settled _ (Right receipt) <- readMessage s k
  MessagePending _ <- readMessage s (key "later")
  Reached (Right original) <- driveUntil s 0 (Message k)
  check (a == ref && b == ref && c == ref && receipt == original)

-- A third-party relay can still return Accepted without submitting a reply.
-- Discover the obligation and use the receiver's idempotent operation key.
orphanedBudget :: IO ()
orphanedBudget = do
  (p,_,_) <- orderInputs
  registry <- shop
  Created _ s <- startOrLoad registry 5 p >>= right
  budget <- right (B.open 200000) >>= newIORef
  let execute action = do
        S.Change command <- pure action
        old <- readIORef budget
        (updated,r) <- right (B.apply (B.version old) command old)
        writeIORef budget updated
        pure (S.BudgetReply r)
  [(k,_)] <- ready . inspect <$> readView s
  Saved (Receipt _ _ (Just x)) <- D.control s (Claim k)
  lease <- acquire s (Worker "original") x 5 >>= right
  Recorded <- dispatch lease (\d -> execute (payload d) >> pure Accepted)
  Loaded _ reopened <- startOrLoad registry 100 p >>= right
  True <- tick reopened 100
  Idle <- driveOne reopened
  [(orphan,Policy MustResolve SameOperationKey)] <- unanswered <$> readView reopened
  check (orphan == x)
  Saved (Receipt _ _ (Just next)) <- D.control reopened (Retry orphan)
  again <- acquire reopened (Worker "recovery") next 5 >>= right
  Recorded <- dispatch again $ \d -> do
    reply <- execute (payload d)
    Fresh _ <- admit reopened (MessageKey "shop" "budget" "reserve") (ReplyTo (deliveryKey d) reply)
    pure Accepted
  Advanced _ (Right _) <- driveOne reopened
  v <- readView reopened
  [] <- pure (unanswered v)
  [(_,S.Change (B.Release _))] <- pure (ready (inspect v))
  final <- readIORef budget
  check (B.reserved final == 110300 && B.version final == 1)

tests :: IO ()
tests = do
  ("Started",2) <- schedule False
  ("Withdrawn",1) <- schedule True
  compete
  backpressure
  laterCancellation
  observation
  uncertainty
  orphanedBudget
  putStrLn "Busy passed: 100 two-worker races, ordering, cancellation, deadline, intake, recovery and exception isolation."
