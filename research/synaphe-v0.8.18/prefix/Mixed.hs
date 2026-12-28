{-# LANGUAGE OverloadedStrings #-}
-- Business acceptance alongside two long histories, with an externally pinned rotation.
module Main where
import qualified Common as C
import Codecs (counterRegistration,businessRegistrations)
import Control.Monad (unless,forM_)
import qualified Data.ByteString as B
import Data.IORef
import Inputs
import System.Environment (getArgs)
import Synaphe.Storage
import Synaphe.Storage.PostgreSQL
import Synaphe.Storage.PostgreSQL.Shadow
import qualified WorkerDemo
import GHC.Clock (getMonotonicTimeNSec)
import qualified Synaphe.Storage.PostgreSQL.Testing as T

main :: IO ()
main = do
  [mode,path] <- getArgs
  let release=Deployment "mixed-v0.8.12"
      request scope=PrefixRequest C.owner C.era release "business/1"
                     (counterRegistration:businessRegistrations) scope Nothing
      backend=registeredBackend (request Original)
      destination="dbname=shadow"
      rotation=ActivationId "rotate"
      check scope = comparePrefix "" Manual (request scope) destination
      verify token = do
        Right previous <- readPin <$> B.readFile (path++".origin")
        Right current <- readPin <$> B.readFile (path++".current")
        Right (PrefixMiss Incomplete) <- check (Activated token) previous
        Right (PrefixReport (PrefixAgrees 4 40036 7) Nothing (Just preview@(CacheMatched 4 bytes charge))) <-
          inspectPrefix (1024*1024*1024) (Just 7) "" Manual (request (Activated token)) destination current
        unless (bytes>0 && charge>=8*bytes) (fail "mixed cache estimate")
        putStrLn ("MATCH mixed 4 40036 7, previous lifetime refused "++show preview)
  case mode of
    name | name=="exercise" || name=="hints" -> do
      Right db <- reopen "" backend Manual
      Right () <- installShadow destination
      target <- newIORef []
      startAt <- newIORef 0
      copies <- newIORef (0::Int)
      let observeCopy (T.Copied _ k)=modifyIORef' copies (+k)
          observeCopy _=pure ()
          mark stage=do
            now <- getMonotonicTimeNSec
            since <- readIORef startAt
            n <- readIORef copies
            putStrLn (unwords ["WORK",name,stage,"ns",show (now-since),"copied",show n])
          handover businessRuns = do
            Right old <- capturePrefix "" Manual (request Original) destination
            B.writeFile (path++".origin") (pinBytes old)
            Right (PrefixAgrees 4 40036 0) <- check Original old
            Right (point,plan) <- prepareStop db release
            B.writeFile path (manifestBytes point)
            Right () <- takeOfflinePrepared plan point
            Right permit <- verifyOffline "" backend Manual release point
            Right token <- activate permit rotation
            Left Fenced <- checkReady db
            close db
            Right current <- capturePrefix "" Manual (request (Activated token)) destination
            B.writeFile (path++".current") (pinBytes current)
            -- Exclude the standalone diagnostic from the serving timer.
            putStrLn ("BUSINESS IDs "++show businessRuns)
            getMonotonicTimeNSec >>= writeIORef startAt
            let open=if name=="hints" then openActivatedWithHints (1024*1024*1024) businessRuns else openActivated
            Right live <- open "" backend Manual release token
            mark "Ready"
            writeIORef target [(token,live)]
            pure (storage (T.instrument live observeCopy))
      WorkerDemo.exerciseObserved mark C.owner C.era (storage db) (\t -> advanceTo db t >>= either (fail.show) pure) handover
      [(token,live)] <- readIORef target
      close live
      verify token
    "restart" -> do
      Right point <- readManifest <$> B.readFile path
      Right (Active token) <- checkActivation "" backend Manual release point rotation
      verify token
      Right db <- openActivated "" backend Manual release token
      forM_ [1,2] $ \j -> do
        Created rid <- C.get db (Outcome (C.req (key j "start") (StartOrLoad (start j))))
        unless (rid==run j) (fail "binding")
        NoWork <- C.get db (NextWork rid)
        v <- C.get db (ByRun rid)
        unless (workflowRev v==Rev 10000 && length (turns v)==10000) (fail "counter changed")
      Right (Page [] Nothing Nothing) <- discover (storage db) Nothing 10
      close db
      putStrLn "PASS pinned mixed restart, two 10000-turn counters unchanged and no pending work"
    _ -> fail "mode"
