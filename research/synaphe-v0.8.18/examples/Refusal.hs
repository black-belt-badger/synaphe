-- Replay the Quint receiver race through the host. A callback can outlive
-- its lease. The publication and the refusal share one receiver cell.
module Refusal (Schedule(..), replay, demo) where

import Control.Monad (forM_, unless)
import Data.IORef
import qualified Approval as A
import qualified Publisher as P
import Synaphe.Deterministic
import Synaphe.Runtime
import Synaphe.Runtime.Simulation (simulateTimers, simulate)

data Schedule = ObserveFirst | RefuseFirst | PublishFirst | LostRefusal | LostPublication
  deriving (Bounded, Enum, Eq, Show)

right :: Show err => Either err a -> IO a
right = either (fail . show) pure

replay :: Schedule -> IO (A.Result, Int, Outcome)
replay schedule = do
  registry <- newRegistry "refusal" A.publicationKey A.workflow
  Created _ store <- startOrLoad registry 0 A.draft >>= right
  receiver <- newIORef P.empty
  let turn cmd = readView store >>= right . flip simulate cmd >>= commit
      grant = do
        [(key,_)] <- ready . inspect <$> readView store
        Saved (Receipt _ Continuing (Just attempt)) <- turn (Claim key)
        lease <- acquire store (Worker "Alice") attempt 1 >>= right
        pure (key,lease)
      answer event = do
        (key,lease) <- grant
        Recorded <- dispatch lease (const (pure Accepted))
        Saved (Receipt _ Continuing Nothing) <- turn (Reply key event)
        pure ()
      record op = do
        result <- atomicModifyIORef' receiver $ \ledger -> case op ledger of
          Left err -> (ledger,Left err)
          Right (next,proof) -> (next,Right proof)
        right result
      signal observation = do
        [k] <- listeners . inspect <$> readView store
        Saved (Receipt _ outcomeOfTurn Nothing) <- turn (Signal k (A.Investigated A.Owner observation))
        case (observation,outcomeOfTurn) of
          (P.NoRecordYet _,Continuing) -> pure ()
          (P.Final proof,Completed result)
            | P.decision proof == P.Published && result == A.Done -> pure ()
            | P.decision proof == P.Refused && result == A.ExecutionExcluded -> pure ()
          _ -> fail "unexpected investigation receipt"
  answer A.fakeModel
  [slot] <- listeners . inspect <$> readView store
  Saved (Receipt _ Continuing Nothing) <- turn (Signal slot (A.Approved A.Owner A.example))
  Waiting (A.Authorized auth) <- status . inspect <$> readView store
  (tool,permit) <- grant
  outcome <- dispatch permit $ \delivery -> do
    unless (payload delivery == A.RunTool auth && deliveryKey delivery == tool)
      (fail "wrong dispatch")
    True <- tick store 4
    Right [Receipt _ Continuing Nothing] <- simulateTimers store
    Waiting (A.Investigating _ 1) <- status . inspect <$> readView store
    case schedule of
      ObserveFirst -> do
        missing <- readIORef receiver >>= right . P.inspectKey A.example
        signal missing
        Waiting (A.Investigating _ 2) <- status . inspect <$> readView store
        _ <- record (P.publish 4 auth)
        readIORef receiver >>= right . P.inspectKey A.example >>= signal
      RefuseFirst -> record (P.refuseOrReport A.example) >>= signal . P.Final
      PublishFirst -> do
        _ <- record (P.publish 4 auth)
        record (P.refuseOrReport A.example) >>= signal . P.Final
      LostRefusal -> do
        _ <- record (P.refuseOrReport A.example)
        _ <- record (P.publish 4 auth)
        record (P.refuseOrReport A.example) >>= signal . P.Final
      LostPublication -> do
        _ <- record (P.publish 4 auth)
        _ <- record (P.refuseOrReport A.example)
        record (P.refuseOrReport A.example) >>= signal . P.Final
    -- First actual arrival in RefuseFirst, a duplicate in other schedules.
    proof <- record (P.publish 4 auth)
    view <- readView store
    Left Duplicate <- pure (simulate view (Reply tool (A.Reported proof)))
    pure (case P.decision proof of P.Published -> Accepted; P.Refused -> ReceiverRefused)
  Finished result <- status . inspect <$> readView store
  n <- P.writes <$> readIORef receiver
  pure (result,n,outcome)

demo :: IO ()
demo = do
  putStrLn "Receiver race / workflow result / publications / sender outcome"
  forM_ [minBound..maxBound] $ \order -> do
    result <- replay order
    putStrLn (show order ++ "  " ++ show result)
