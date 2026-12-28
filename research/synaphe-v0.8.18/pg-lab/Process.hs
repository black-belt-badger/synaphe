{-# LANGUAGE OverloadedStrings #-}
-- Exact stop points. A separate parent kills this process while it is
-- blocked reading the control pipe. A marker is never a workflow reply.
module Process where

import Control.Monad (unless,when)
import qualified Data.Binary as Bin
import System.Environment (getEnv)
import System.IO (hFlush,stdout)
import qualified Synaphe as S
import Synaphe.Storage
import Synaphe.Storage.Backend (Backend(..))
import qualified Synaphe.Storage.Conformance as C
import Synaphe.Storage.Program
import Synaphe.Storage.PostgreSQL
import Synaphe.Storage.PostgreSQL.Testing

owner :: Authority
owner = Authority "bookshop-and-press"
era :: Epoch
era = Epoch 1

open :: Bool -> [Program] -> IO PostgreSQL
open creating ps = do
  let backend = Backend owner era ps
  k <- read <$> getEnv "SYNAPHE_TEST_JOURNALS"
  if creating then do
      Right () <- installSchema ""
      initialize "" backend Manual k >>= either (fail . show) pure
    else reopen "" backend Manual >>= either (fail . show) pure

request :: String -> Command a -> Request a
request k = Request owner era (OpId k)

apply :: PostgreSQL -> String -> Command a -> IO a
apply db k cmd = do
  response <- submit (storage db) (request k cmd)
  case response of
    Applied value -> pure value
    Aborted err -> fail (k ++ " aborted " ++ show err)
    _ -> fail (k ++ " did not commit freshly")

get :: PostgreSQL -> Query a -> IO a
get db q = do
  Right (Found value) <- observe (storage db) q
  pure value

block :: String -> IO ()
block point = do
  putStrLn ("BARRIER " ++ point)
  hFlush stdout
  _ <- getLine
  fail "parent released a fatal barrier"

barrier :: String -> Boundary -> IO ()
barrier point boundary = case (point,boundary) of
  ("before",BeforeSQLCommit) -> block point
  ("after",AfterSQLCommit) -> block point
  _ -> pure ()

cutPort :: PostgreSQL -> String -> Storage IO
cutPort db point = (storage db) { submit = submitWith db (barrier point) }

-- Restart reoffers the exact prefix. Every preceding command must replay.
-- The target's exact original arguments come from deterministic inputs,
-- historical receipts and the caller's saved publication plan.
matrix :: Bool -> String -> String -> IO ()
matrix dying target point = do
  db <- open dying [Program C.fixture]
  let run :: (Eq a,Show a) => String -> Command a -> IO a
      run name cmd = do
        let op = request name cmd
        if dying then do
          let port = if name == target then cutPort db point else storage db
          Applied value <- submit port op
          when (name == target) (fail "missed barrier")
          pure value
        else do
          before <- observe (storage db) (Outcome op)
          answer <- submit (storage db) op
          value <- case (name == target && point == "before",before,answer) of
            (True,Right NotObserved,Applied x) -> pure x
            (False,Right (Found x),Replayed y) | x == y -> pure x
            _ -> fail ("unexpected recovered receipt for " ++ name ++ " " ++ show before)
          when (name == target) $ do
            -- A second cold audit after the retry catches a missing side write.
            fresh <- open False [Program C.fixture]
            Replayed copy <- submit (storage fresh) op
            unless (copy == value) (fail "recovered receipt changed")
          pure value
  Created rid <- run "start" (StartOrLoad (identify C.fixture 1))
  let proceed k = when (target /= k)
  proceed "start" $ do
    let env = Envelope rid (Message "test" "caller" "mail") (LiveSignal (S.Label "in")) (putEvent C.fixture False)
    Inserted _ <- run "admit" (Admit env)
    proceed "admit" $ do
      when dying $ do
        Just p <- get db (NextPlan rid)
        Bin.encodeFile "request.bin" p
      plan <- Bin.decodeFile "request.bin"
      Saved (Rejected _) <- run "publish" (Publish plan)
      proceed "publish" $ do
        let label = S.Label "task"
        Right _ <- run "reserve" (Reserve rid label KeepOpen (Duration 1))
        proceed "reserve" $ do
          Saved (Accepted (Turn _ _ _ (Just x))) <- run "local" (Local rid (Rev 0) (Claim label))
          proceed "local" $ do
            Right g <- run "acquire" (Acquire rid x (Worker "Alice") (Duration 2))
            proceed "acquire" $ do
              Right _ <- run "begin" (Begin g)
              proceed "begin" $ do
                if target == "recover" then do
                  Unconfirmed <- run "finish" (Finish g Unknown)
                  when dying $ advanceTo db 2 >>= either (fail . show) pure
                  Right (Slot _ _ _ 10 _) <- run "recover" (ReserveDispatch rid label PauseFresh (Duration 50))
                  pure ()
                else do
                  RecordedOutcome <- run "finish" (Finish g Delivered)
                  pure ()
