{-# LANGUAGE OverloadedStrings #-}
-- A live and a cold handle at the same four-run terminal.
module Main where

import Control.Monad (unless, forM, forM_)
import qualified Data.ByteString as B
import Data.IORef
import qualified Common as C
import Codecs (counterRegistration,businessRegistrations)
import Synaphe.Storage
import Synaphe.Storage.Backend (RunHead(..))
import Synaphe.Storage.PostgreSQL
import Synaphe.Storage.PostgreSQL.Shadow
import qualified Synaphe.Storage.PostgreSQL.Testing as T
import qualified WorkerDemo
import System.Environment (getArgs)
import System.IO (hSetBuffering,BufferMode(..),stdout)

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  [mode,limiter,capText,hintPolicy,phasePairs] <- getArgs
  let cap = read capText :: Integer
      roomy = 512*1024*1024
      handleCap = if limiter=="handle" then cap else roomy
      processCap = if limiter=="process" then cap else roomy
      release = Deployment "synaphe16-switch-review"
      req = PrefixRequest C.owner C.era release "business/1" (counterRegistration:businessRegistrations)
      backend = registeredBackend (req Original Nothing)
      dest = "dbname=shadow"
      rotation = ActivationId "review"
      business = [Run 3,Run 4]
      counters = [Run 1,Run 2]
      hints = case hintPolicy of
        "business" -> business
        "background" -> [Run 1,Run 2]
        _ -> []
      requested = zipWith RunHead [Run 1,Run 2,Run 3,Run 4] [257,257,17,22]
      open token = openActivatedWithSharedCache handleCap hints "" backend Manual release token
      inspect token terminal = do
        Right pin <- readPin <$> B.readFile "cut"
        Right (PrefixReport (PrefixAgrees 4 548 7) Nothing (Just preview)) <-
          inspectSharedPrefix handleCap hints (Just 7) "" Manual
            (req (Activated token) (Just terminal)) dest pin
        0 <- T.retainedBytes
        putStrLn ("PREVIEW "++show preview)
      checkCharge live = do
        total <- T.retainedBytes
        charge <- T.cacheEstimate live
        unless (total==charge && charge<=cap) (fail "retained limit")
      placed stage live = do
        checkCharge live
        placement <- cachePlacement live requested
        let held = [(i,n) | (RunHead (Run i) n,_)<-residentHeads placement]
        putStrLn (unwords ["HELD",stage,show held,show (residualBytes placement)])
      copies live order = forM order $ \rid -> do
        n <- newIORef (0::Int)
        let tally (T.Copied _ k) = modifyIORef' n (+k)
            tally _ = pure ()
        work <- C.get (T.instrument live tally) (NextWork rid)
        unless (work==(if rid `elem` business then RunComplete else NoWork)) (fail "work")
        checkCharge live
        readIORef n
      measurePhase live cycleNo name order = do
        counts <- copies live order
        let first = sum (take 4 counts)
            late = sum (drop 4 counts)
        putStrLn (unwords ["PHASE",cycleNo,name,show first,show late,show (sum counts),show counts])
        placed name live
      terminalProbe live terminal = do
        placed "OPEN" live
        let rounds = read phasePairs
            pair = concat . replicate (abs rounds)
            mixed = concat (replicate 4 [Run 1,Run 3,Run 2,Run 4])
        case mode of
          "active" -> forM_ ["1","2","3"] $ \cycleNo -> do
            let purePhases = [("business",business),("counters",counters)]
            forM_ (if rounds<0 then reverse purePhases else purePhases) $ \(name,ids) ->
              measurePhase live cycleNo name (pair ids)
            measurePhase live cycleNo "mixed" mixed
          "fresh" -> measurePhase live "0" hintPolicy (pair hints)
          _ -> fail "mode"
        Right (Page [] Nothing Nothing) <- discover (storage live) Nothing 10
        Right after <- restoreManifest live release
        unless (after==terminal) (fail "changed terminal")
        close live
        0 <- T.retainedBytes
        pure ()
  True <- configureRecovery roomy roomy
  putStrLn (unwords ["CASE",mode,limiter,show cap,hintPolicy])
  case mode of
    "active" -> do
      Right db <- reopen "" backend Manual
      Right () <- installShadow dest
      ref <- newIORef []
      copied <- newIORef (0::Int)
      let tally (T.Copied _ k) = modifyIORef' copied (+k)
          tally _ = pure ()
          marker stage = do
            [(_,live)] <- readIORef ref
            checkCharge live
            n <- readIORef copied
            putStrLn (unwords ["WORK",stage,show n])
          handover ids = do
            unless (ids==business) (fail "unexpected run IDs")
            Right (point,plan) <- prepareStop db release
            B.writeFile "point" (manifestBytes point)
            Right () <- takeOfflinePrepared plan point
            Right permit <- verifyOffline "" backend Manual release point
            Right token <- activate permit rotation
            Left Fenced <- checkReady db
            close db
            Right pin <- capturePrefix "" Manual (req (Activated token) Nothing) dest
            B.writeFile "cut" (pinBytes pin)
            True <- configureRecovery roomy processCap
            Right live <- open token
            writeIORef ref [(token,live)]
            placed "AT-CUT" live
            pure (storage (T.instrument live tally))
      WorkerDemo.exerciseObserved marker C.owner C.era (storage db)
        (\t -> advanceTo db t >>= either (fail.show) pure) handover
      marker "IntentsResolved"
      [(_,live)] <- readIORef ref
      Right terminal <- restoreManifest live release
      B.writeFile "terminal" (manifestBytes terminal)
      terminalProbe live terminal
    "fresh" -> do
      Right point <- readManifest <$> B.readFile "point"
      Right terminal <- readManifest <$> B.readFile "terminal"
      Right (Active token) <- checkActivation "" backend Manual release point rotation
      True <- configureRecovery roomy processCap
      inspect token terminal
      Right live <- open token
      terminalProbe live terminal
    _ -> fail "mode"
