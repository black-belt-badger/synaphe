{-# LANGUAGE RankNTypes #-}
-- Separate Cabal package. No source path to Synaphe, no Memory or private
-- imports. A deliberately slow test driver retains only strict record bytes.
module Main (main) where

import Control.Concurrent.MVar
import Control.Monad (unless)
import qualified Data.ByteString as BS
import Data.Functor.Identity (Identity,runIdentity)
import Data.IORef
import Data.List (find,nub)
import Synaphe (Time)
import Synaphe.Storage
import Synaphe.Storage.Backend
import Synaphe.Storage.Conformance
import Synaphe.Storage.Program (Program(..),identify)

data Log = Log Time [BS.ByteString]
type Cell = MVar (Maybe Log)

-- Re-index each read from the log, independently of Memory's full-authority
-- replay path. One log entry can have a receipt but no run delta.
load :: Backend -> Log -> Either Failure (Access Identity,[StoredRun])
load backend (Log t bytes) = do
  rows <- mapM decodeRecord bytes
  let ids = [rid | row <- rows, Just (RunHead rid _) <- [recordHead row]]
      rebuild rid = case [row | row <- rows, Just (RunHead r _) <- [recordHead row], r == rid] of
        prefix@(lastRow:_) | Just h <- recordHead lastRow -> restoreRun backend h (reverse prefix)
        _ -> Left Corrupt
  runs <- mapM rebuild (nub ids)
  let views = map imageOf runs
      bindings = [(runId v,binding v) | v <- views]
      owners = [r | (_,Start _ _ _ rs) <- bindings, r <- rs]
      inbox = concatMap mailbox views
      db = Access
        { operationAt = \k -> pure (find ((==k) . recordId) rows)
        , startAt = \k -> pure (find (\(_,Start other _ _ _) -> k == other) bindings)
        , resourceTaken = \r -> pure (r `elem` owners)
        , messageAt = \k -> pure (find (\(Envelope _ other _ _,_) -> k == other) inbox)
        , runAt = \r -> pure (find ((==r) . runId . imageOf) runs)
        , allocate = pure (Run (11 * fromIntegral (length runs + 1)))
        , gateTime = pure t
        }
  pure (db,runs)

submitLog :: Backend -> Cell -> Maybe Loss -> Request a -> IO (Write a)
submitLog backend cell cut req = case prepare backend req of
  Left err -> pure (Aborted err)
  Right prepared -> modifyMVar cell $ \live -> case (live,cut) of
    (Nothing,_) -> pure (live,Aborted Fenced)
    (_,Just BeforeCommit) -> pure (live,InDoubt req)
    (Just logData@(Log t rows),_) -> do
      let plan = do
            (db,_) <- load backend logData
            runIdentity (decide db prepared)
          reply next result = pure (next,case cut of Just AfterCommit -> InDoubt req; _ -> result)
      case plan of
        Left err -> pure (live,Aborted err)
        Right Conflict -> reply live BindingConflict
        Right (Duplicate value) -> reply live (Replayed value)
        Right (CommitNeeded batch) -> do
          let bytes = encodeRecord (record batch)
          unless (recordHead (record batch) == (runHead <$> changedRun batch)) (fail "wrong index delta")
          BS.length bytes `seq` reply (Just (Log t (bytes:rows))) (Applied (answer batch))

driver :: Backend -> Cell -> Driver
driver backend cell = Driver api advance (submitLog backend cell . Just) reopen
  where
    api = Storage (submitLog backend cell Nothing)
      (\q -> readLog (\_ (db,_) -> runIdentity (query backend db q)))
      (\cursor n -> readLog (\t (_,runs) -> scan backend t runs cursor n))
    readLog :: (Time -> (Access Identity,[StoredRun]) -> Either Failure a) -> IO (Either Failure a)
    readLog f = do
      state <- readMVar cell
      pure $ case state of
        Nothing -> Left Fenced
        Just book@(Log t _) -> load backend book >>= f t
    advance now = modifyMVar cell $ \live -> case live of
      Nothing -> pure (live,Left Fenced)
      Just (Log old bytes)
        | now < old -> pure (live,Left ClockRegression)
        | otherwise -> pure (Just (Log now bytes),Right ())
    reopen = do
      Just (Log t rows) <- swapMVar cell Nothing
      driver backend <$> newMVar (Just (Log t (map BS.copy rows)))

factory :: Factory
factory a e ps use = newMVar (Just (Log 0 [])) >>= use . driver (Backend a e ps)

-- A missing host record can leave the workflow Rev unchanged.
prefixChecks :: IO ()
prefixChecks = do
  let a = Authority "prefix"
      e = Epoch 2
      backend = Backend a e [Program fixture]
  cell <- newMVar (Just (Log 0 []))
  let send k cmd = submitLog backend cell Nothing (Request a e (OpId k) cmd)
  Applied (Created rid) <- send "s" (StartOrLoad (identify fixture 1))
  Right (Found (ClaimEffect _ k)) <- observe (port (driver backend cell)) (NextWork rid)
  Applied (Right _) <- send "reserve" (Reserve rid k KeepOpen (Duration 1))
  Applied (Saved (Accepted _)) <- send "claim" (Local rid (Rev 0) (Claim k))
  Just (Log _ bytes) <- readMVar cell
  [start,slotRow,claim] <- either (fail . show) pure (mapM decodeRecord (reverse bytes))
  Just expected <- pure (recordHead claim)
  let rebuild = restoreRun backend expected
      corrupt xs = case rebuild xs of Left Corrupt -> True; _ -> False
  Right restored <- pure (rebuild [start,slotRow,claim])
  unless (workflowRev (imageOf restored) == Rev 1 && expected == RunHead rid 3 &&
          all corrupt [[start,claim],[start,slotRow],[start,slotRow,slotRow,claim],[],[claim,start]])
    (fail "invalid prefix accepted")
  Left Fenced <- pure (restoreRun (Backend a (Epoch 3) [Program fixture]) expected [start,slotRow,claim])
  Right prefix <- pure (restoreRun backend (RunHead rid 1) [start])
  Right middle <- pure (extendRun backend prefix (RunHead rid 2) [slotRow])
  Right full <- pure (extendRun backend middle expected [claim])
  Right same <- pure (extendRun backend full expected [])
  unless (imageOf same == imageOf restored) (fail "incremental replay diverged")
  Left Corrupt <- pure (extendRun backend prefix expected [claim])
  Left Corrupt <- pure (extendRun backend prefix expected [slotRow,slotRow])
  Left Corrupt <- pure (extendRun backend prefix expected [slotRow])
  Left Corrupt <- pure (extendRun backend middle (RunHead (Run 99) 2) [])
  Left Fenced <- pure (extendRun (Backend a (Epoch 3) [Program fixture]) middle expected [claim])
  Left Incompatible <- pure (extendRun (Backend a e []) middle expected [claim])
  -- A valid step 3 from another history reuses the start key in this prefix.
  alternate <- newMVar (Just (Log 0 []))
  let alt name cmd = submitLog backend alternate Nothing (Request a e (OpId name) cmd)
  Applied (Created _) <- alt "other" (StartOrLoad (identify fixture 1))
  Applied (Right _) <- alt "reserve" (Reserve rid k KeepOpen (Duration 1))
  Applied (Saved (Accepted _)) <- alt "s" (Local rid (Rev 0) (Claim k))
  Just (Log _ (lastBytes:_)) <- readMVar alternate
  Right reused <- pure (decodeRecord lastBytes)
  Left Corrupt <- pure (extendRun backend middle expected [reused])
  putStrLn "External driver: suffix equivalence, gaps, prefix key reuse, registration and epoch checked."
  Left Corrupt <- pure (decodeRecord (BS.init (encodeRecord claim)))
  Left Corrupt <- pure (decodeRecord (BS.snoc (encodeRecord claim) 0))
  putStrLn "External driver: rejected missing, duplicate, reordered, wrong-epoch and malformed records."

-- Instrument the driver boundary. The clock comes after protected reads.
-- Neither receipt recovery nor full replay may allocate a fresh ID.
readOrder :: IO ()
readOrder = do
  let a = Authority "reads"
      e = Epoch 1
      backend = Backend a e [Program fixture]
      request i = Request a e (OpId "start") (StartOrLoad (identify fixture i))
  trace <- newIORef ([] :: [String])
  let step label value = modifyIORef' trace (label:) >> pure value
      db = Access
        { operationAt = \_ -> step "op" Nothing
        , startAt = \_ -> step "start" Nothing
        , resourceTaken = \_ -> step "resource" False
        , messageAt = \_ -> fail "unrelated mailbox lookup"
        , runAt = \_ -> step "run" Nothing
        , allocate = step "allocate" (Run 73)
        , gateTime = step "clock" 4 }
  Right p <- pure (prepare backend (request 11))
  Starting _ [_,_] <- pure (scopes p)
  Right (CommitNeeded batch) <- decide db p
  ["op","start","resource","resource","allocate","clock"] <- reverse <$> readIORef trace
  let row = record batch
      cold = db { gateTime = fail "sampled live time during recovery"
                , allocate = fail "allocated a new run during recovery" }
      duplicate = cold { operationAt = \_ -> pure (Just row)
                       , startAt = \_ -> fail "consulted current start for historical receipt" }
  Right (Just previous) <- replay backend cold row
  RunHead (Run 73) 1 <- pure (runHead previous)
  Right (Duplicate (Created (Run 73))) <- decide duplicate p
  Right changed <- pure (prepare backend (request 12))
  Right Conflict <- decide duplicate changed
  Right (Found (Created (Run 73))) <- query backend duplicate (Outcome (request 11))
  putStrLn "External driver: gate sampled last, duplicate resolved first, replay preserved sparse allocation."

main :: IO ()
main = readOrder >> prefixChecks >> conformance factory
