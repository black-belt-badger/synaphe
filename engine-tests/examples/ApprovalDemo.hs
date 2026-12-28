-- Force both sides of the authorization window using only simulated time.
module ApprovalDemo (Schedule(..), run, demo) where

import Control.Monad (forM_, unless)
import Data.IORef
import qualified Approval as A
import qualified Publisher as P
import Cancellation (turn)
import StartDemo (editor,perform,right)
import Synaphe.Deterministic
import Synaphe.Runtime
import Synaphe.Runtime.Simulation (simulateTimers)

data Schedule = DashboardFirst | FailedNotice | NoDecision | StartTooLate | PacketTooLate | LateProof
  deriving (Bounded, Enum, Eq, Show)

run :: Schedule -> IO (A.Result,Int)
run schedule = do
  registry <- editor
  Created rid store <- startOrLoad registry 0 A.draft >>= right
  perform store (const (pure A.fakeModel))
  let slot = EffectId rid A.decisionSlot
  ledger <- newIORef P.empty
  let notify (A.Notify p 5) = pure (A.Notification p A.NoticeFailed)
      notify _ = fail "wrong notice"
  case schedule of
    FailedNotice -> do
      perform store notify
      Waiting (A.Reviewing _ 5 (Just A.NoticeFailed)) <- status . inspect <$> readView store
      pure ()
    _ -> pure ()
  if schedule == NoDecision then do
    True <- tick store 6
    Right [Receipt _ (Completed A.ExpiredApproval) Nothing] <- simulateTimers store
    pure ()
  else do
    True <- tick store 2
    Saved (Receipt _ Continuing Nothing) <- turn store (Signal slot (A.Approved A.Owner A.example))
    [(key,A.RunTool grant)] <- ready . inspect <$> readView store
    unless (A.issuedAt grant == 2 && A.validUntil grant == 7) (fail "grant window changed")
    Saved (Receipt _ Continuing (Just x)) <- turn store (Claim key)
    lease <- acquire store (Worker "Alice") x 20 >>= right
    if schedule == StartTooLate then do
      True <- tick store 7
      NotStarted <- dispatch lease (const (fail "late callback started"))
      True <- tick store 100
      Right [Receipt _ (Completed A.AuthorizationExpired) Nothing] <- simulateTimers store
      pure ()
    else do
      True <- tick store 6
      result <- dispatch lease $ \delivery -> do
        A.RunTool authorization <- pure (payload delivery)
        -- The receiver receives the packet at 6 or at the exclusive cutoff.
        let arrival = if schedule == PacketTooLate then 7 else 6
        True <- tick store arrival
        (updated,proof) <- readIORef ledger >>= right . P.publish arrival authorization
        writeIORef ledger updated
        pure (if P.decision proof == P.Published then Accepted else ReceiverRefused)
      unless (result == (if schedule == PacketTooLate then Unconfirmed ReceiverRefused else Recorded))
        (fail "unexpected transport result")
      -- A transport refusal cannot settle a publication. Obtain the actual
      -- terminal receipt, including when a successful result arrives late.
      Just (PossibleExecution _ (Just 9)) <- lookup key . lifecycle . inspect <$> readView store
      if schedule == LateProof then do
        True <- tick store 10
        Right [Receipt _ Continuing Nothing] <- simulateTimers store
        Waiting (A.Investigating _ 1) <- status . inspect <$> readView store
        pure ()
      else pure ()
      P.Final proof <- readIORef ledger >>= right . P.inspectKey A.example
      Saved (Receipt _ (Completed _) Nothing) <- turn store (Reply key (A.Reported proof))
      pure ()
  final <- readView store
  Finished outcome <- pure (status (inspect final))
  restored <- right (restore A.workflow (journal final))
  unless (snapshot restored == inspect final && null (outbox final)) (fail "approval replay or cleanup")
  n <- P.writes <$> readIORef ledger
  pure (outcome,n)

demo :: IO ()
demo = do
  putStrLn "Review before 5 / approve at 2 / publish before 7 / (outcome,writes)"
  forM_ [minBound..maxBound] $ \s -> do
    result <- run s
    putStrLn (show s ++ "  " ++ show result)
