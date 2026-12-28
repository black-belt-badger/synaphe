-- A trusted application has already authorised the cancellation request.
-- Run the same schedules against a real simulated order and an approved tool.
module Cancellation (Schedule(..), fx, ai, demo, approved, turn) where

import Control.Monad (unless, forM_)
import Data.IORef
import qualified Approval as A
import qualified Budget as B
import qualified FX as F
import qualified Publisher as Pub
import qualified Purchasing as P
import qualified Saga as S
import qualified Simulator as Ref
import StartDemo (Host, ApprovalHost, perform, right, shop, editor)
import Synaphe
import Synaphe.Deterministic
import Synaphe.Runtime
import Synaphe.Runtime.Simulation (simulate)

data Schedule = CancelQueued | CancelClaimed | CancelLease | DispatchWins
  deriving (Bounded, Enum, Eq, Show)

turn :: (Eq e, Show err) => Host i s e a err r -> Command e -> IO (Commit err r)
turn store cmd = readView store >>= right . flip simulate cmd >>= commit

approved :: IO ApprovalHost
approved = do
  registry <- editor
  Created _ store <- startOrLoad registry 0 A.draft >>= right
  perform store (const (pure A.fakeModel))
  -- Approval from the dashboard can win before the notice is delivered.
  [slot] <- listeners . inspect <$> readView store
  Saved (Receipt _ Continuing Nothing) <- turn store (Signal slot (A.Approved A.Owner A.example))
  pure store

-- Return the effect key for the receiver's delayed business report.
compete :: (Eq e, Show err) => Schedule -> Host i s e a err r -> Time
        -> (a -> IO e) -> IO (EffectId,Maybe e)
compete schedule store at invoke = do
  [(k,_)] <- ready . inspect <$> readView store
  response <- newIORef Nothing
  let acceptWithdrawal action = do
        Saved (Receipt _ result Nothing) <- action
        case result of
          DefinitionFault fault -> fail (show fault)
          _ -> pure ()
      withdraw = acceptWithdrawal (turn store (Cancel k))
      leased x = do
        True <- tick store at
        before <- readView store
        Left LeaseRequired <- pure (simulate before (BeginDispatch k (attemptNumber x)))
        candidate <- right (simulate before (Cancel k))
        lease <- acquire store (Worker "Alice") x 10 >>= right
        [(_,Leased {})] <- outbox <$> readView store
        if schedule == CancelLease then do
          acceptWithdrawal (commit candidate)
          NotStarted <- dispatch lease (const (fail "cancelled callback ran"))
          pure ()
        else do
          Recorded <- dispatch lease $ \delivery -> do
            -- Pause immediately after the start transition, before the receiver.
            Reload <- commit candidate
            view <- readView store
            Left ExecutionPossible <- pure (simulate view (Cancel k))
            Just (PossibleExecution actual (Just due)) <- pure (lookup k (lifecycle (inspect view)))
            unless (actual == x && due == at+3) (fail "response timeout did not start at dispatch")
            event <- invoke (payload delivery)
            writeIORef response (Just event)
            pure Accepted
          acknowledged <- readView store
          [(_,Delivered)] <- pure (outbox acknowledged)
          Just PossibleExecution {} <- pure (lookup k (lifecycle (inspect acknowledged)))
          Left ExecutionPossible <- pure (simulate acknowledged (Cancel k))
          -- Withhold the report until the workflow has entered recovery.
          True <- tick store (at+3)
          [(_,timer)] <- timers . inspect <$> readView store
          Saved (Receipt _ Continuing Nothing) <- turn store (Fire timer)
          uncertain <- readView store
          Just (Uncertain _) <- pure (lookup k (lifecycle (inspect uncertain)))
          Left ExecutionPossible <- pure (simulate uncertain (Cancel k))
          pure ()
  case schedule of
    CancelQueued -> withdraw
    _ -> do
      Saved (Receipt _ Continuing (Just x)) <- turn store (Claim k)
      claimed <- readView store
      Just (Claimed _) <- pure (lookup k (lifecycle (inspect claimed)))
      unless (null (inFlight (inspect claimed))) (fail "claim created exposure")
      if schedule == CancelClaimed then withdraw else leased x
  result <- readIORef response
  pure (k,result)

fx :: Schedule -> IO (S.Phase, Int, Integer, Integer)
fx schedule = do
  ((_,b),(s,_),_) <- right (Ref.prepare Ref.Printer)
  let order@(F.Order oid@(F.OrderId req) _) = S.order s
  registry <- shop
  Created _ store <- startOrLoad registry 5 (P.Purchase (S.invoice s) req order) >>= right
  budget <- right (B.open 200000) >>= newIORef
  bank <- newIORef b
  let change (S.Change cmd) = do
        current <- readIORef budget
        (updated,receipt) <- right (B.apply (B.version current) cmd current)
        writeIORef budget updated
        pure (S.BudgetReply receipt)
      change _ = fail "expected bookkeeping"
      sendOrder (S.Submit o) = do
        current <- readIORef bank
        (updated,report) <- right (F.execute (F.Tick 6) o current)
        writeIORef bank updated
        pure (S.BankReply report)
      sendOrder _ = fail "wrong bank action"
  perform store change
  (key,delayed) <- compete schedule store 6 sendOrder
  held <- readIORef budget
  unless (B.reserved held == 110300) (fail "hold lost before settlement")
  case delayed of
    Nothing -> do
      [(_,S.Change (B.Release _))] <- ready . inspect <$> readView store
      pure ()
    Just fill -> do
      [(_,S.Enquire _)] <- ready . inspect <$> readView store
      Saved (Receipt _ Continuing Nothing) <- turn store (Reply key fill)
      pure ()
  perform store change
  final <- readView store
  Finished result <- pure (status (inspect final))
  replayed <- right (restore P.purchase (journal final))
  unless (snapshot replayed == inspect final) (fail "FX replay diverged")
  book <- readIORef bank
  values <- readIORef budget
  let executions = maybe 0 (const 1) (F.execution oid book)
  pure (result,executions,B.spent values,B.available values)

ai :: Schedule -> IO (A.Result,Int)
ai schedule = do
  store <- approved
  target <- newIORef Pub.empty
  let publish (A.RunTool p) = do
        (updated,proof) <- readIORef target >>= right . Pub.publish 1 p
        writeIORef target updated
        pure (A.Reported proof)
      publish _ = fail "wrong tool action"
  (key,delayed) <- compete schedule store 1 publish
  case delayed of
    Nothing -> pure ()
    Just proof -> do
      Waiting (A.Investigating _ _) <- status . inspect <$> readView store
      Saved (Receipt _ (Completed A.Done) Nothing) <- turn store (Reply key proof)
      pure ()
  final <- readView store
  Finished result <- pure (status (inspect final))
  replayed <- right (restore A.workflow (journal final))
  unless (snapshot replayed == inspect final) (fail "AI replay diverged")
  count <- Pub.writes <$> readIORef target
  pure (result,count)

demo :: IO ()
demo = do
  putStrLn "Cancellation / FX (result, fills, booked cents, available cents) / AI (result, publications)"
  forM_ [minBound..maxBound] $ \schedule -> do
    purchase <- fx schedule
    publication <- ai schedule
    putStrLn (show schedule ++ "  " ++ show purchase ++ "  " ++ show publication)
