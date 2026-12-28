{-# LANGUAGE OverloadedStrings #-}
-- A single deadline includes preflight, local queues, connection checkout,
-- database work, and backoff. It never uses the workflow's logical clock.
module Synaphe.Storage.PostgreSQL.Policy where

import Control.Concurrent (threadDelay)
import Control.Exception (Exception, catch, throwIO, try)
import Control.Monad (when)
import qualified Data.ByteString as BS
import Data.IORef
import Data.Word (Word64)
import qualified Database.PostgreSQL.LibPQ as PQ
import qualified Database.PostgreSQL.Simple as Q
import qualified Database.PostgreSQL.Simple.Internal as Driver
import GHC.Clock (getMonotonicTimeNSec)
import System.Random (randomRIO)
import System.Timeout (timeout)
import Synaphe.Storage
import Synaphe.Storage.PostgreSQL.SQL

data Contention = HeadMoved | NoFreeLane | LockUnavailable | Deadlock | SerializationFailure
  deriving (Eq,Show)
data End = CompletedCall | FailedCall | AttemptLimit | DeadlineExpired deriving (Eq,Show)
data Report = Report
  { attemptsMade :: Int, elapsedMicros :: Word64, endReason :: End
  , contentions :: [Contention], lastIncident :: Maybe Incident
  } deriving (Eq,Show)
data Changed = Changed | Saturated deriving Show
instance Exception Changed

data Meter = Meter (IORef Phase) (IORef Proof) Word64 Int
mark :: Meter -> Phase -> IO ()
mark (Meter stage _ _ _) = writeIORef stage

nowUs :: IO Word64
nowUs = (`div` 1000) <$> getMonotonicTimeNSec

remaining :: Meter -> IO Int
remaining (Meter _ _ start limit) = do
  elapsed <- subtract start <$> nowUs
  pure (max 0 (limit - fromIntegral elapsed))

-- Server-side limits also contain abandoned waits. SET LOCAL cannot leak a
-- request's short timeout into a later use of the pooled session.
limitTransaction :: Meter -> Q.Connection -> IO ()
limitTransaction meter db = do
  left <- remaining meter
  let ms = max 1 (left `div` 1000)
      lock = min 4000 (max 1 (ms-1))
  [(_, _)] <- Q.query db
    "SELECT set_config('statement_timeout',?,true),set_config('lock_timeout',?,true)"
    (show (min 20000 ms),show lock) :: IO [(String,String)]
  pure ()

-- The only write commit primitive, including bootstrap and clock changes.
-- A successful SQL command can carry a ROLLBACK tag. Require positive
-- confirmation before returning fresh dispatch authority.
commitSQL :: Meter -> Q.Connection -> IO ()
commitSQL meter@(Meter _ certainty _ _) db = do
  mark meter Commit
  writeIORef certainty Unresolved
  let commit = do
        result <- Driver.exec db "COMMIT"
        _ <- Driver.finishExecute db "COMMIT" result
        tag <- PQ.cmdStatus result
        case tag of
          Just "COMMIT" -> writeIORef certainty Committed
          Just "ROLLBACK" -> writeIORef certainty NoCommit >> stop Unavailable
          _ -> stop Unavailable
  commit `catch` \err -> do
    let code = Q.sqlState err
    when (code `elem` ["40001","40P01"] || BS.take 2 code == "23")
      (writeIORef certainty NoCommit)
    throwIO err
  mark meter Acknowledge

-- Explicit rejection only proves that this attempt did not commit.
data AdminFailure = AdminRejected Incident | CheckPostcondition Incident deriving (Eq,Show)
administer :: (Meter -> IO a) -> IO (Either AdminFailure a)
administer action = do
  stage <- newIORef Prepare
  certainty <- newIORef NoCommit
  result <- capture (action (Meter stage certainty 0 0))
  case result of
    Right x -> pure (Right x)
    Left (Stop f code) -> do
      evidence <- readIORef certainty
      at <- readIORef stage
      let failure = if evidence == NoCommit then AdminRejected else CheckPostcondition
      pure (Left (failure (Incident at f code evidence 0)))

-- Keep the event history on successes too. The final failed acquisition is
-- included even if no more retries are allowed.
bounded :: PostgreSQL -> (Meter -> IO a) -> IO (Either Incident a, Report)
bounded store action = do
  start <- nowUs
  stage <- newIORef Prepare
  certainty <- newIORef NoCommit
  count <- newIORef 0
  events <- newIORef []
  let RetryBudget cap limit = policy store
      meter = Meter stage certainty start limit
      finish reason answer = do
        elapsed <- subtract start <$> nowUs
        n <- readIORef count
        history <- reverse <$> readIORef events
        let info = Report n elapsed reason history (either Just (const Nothing) answer)
        pure (answer,info)
      incident f code = do
        n <- readIORef count
        at <- readIORef stage
        evidence <- readIORef certainty
        pure (Incident at f code evidence (max 0 (n-1)))
      expired = do
        evidence <- readIORef certainty
        bad <- incident (if evidence == NoCommit then Contended else Unavailable) Nothing
        finish DeadlineExpired (Left bad)
      retry n reason bad = do
        modifyIORef' events (reason:)
        if n >= cap then finish AttemptLimit (Left bad) else do
          mark meter Backoff
          traceStep store RetryContention
          let base = case reason of
                HeadMoved -> 150
                NoFreeLane -> 1000
                _ -> 2000
          delay <- randomRIO (0,min 25000 (base * 2 ^ min 8 (n-1)))
          left <- remaining meter
          threadDelay (min left delay)
          loop (n+1)
      loop n = do
        left <- remaining meter
        if left <= 0 then expired else do
          writeIORef count n
          mark meter Prepare
          result <- capture (try (action meter))
          case result of
            Right (Right value) -> finish CompletedCall (Right value)
            Right (Left why) -> do
              let (event,reason) = case why of
                    Changed -> (RetryHead,HeadMoved)
                    Saturated -> (RetryLane,NoFreeLane)
              traceStep store event
              bad <- incident Contended Nothing
              if proof bad == NoCommit then retry n reason bad else finish FailedCall (Left bad)
            Left (Stop f code) -> do
              bad <- incident f code
              case (proof bad,code) of
                (NoCommit,Just "40001") -> retry n SerializationFailure bad
                (NoCommit,Just "40P01") -> retry n Deadlock bad
                (NoCommit,Just "55P03") -> retry n LockUnavailable bad
                _ -> finish FailedCall (Left bad)
  if limit <= 0 then expired
    else if cap <= 0 then incident Contended Nothing >>= finish AttemptLimit . Left
    else timeout limit (loop 1) >>= maybe expired pure
