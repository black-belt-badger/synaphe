{-# LANGUAGE OverloadedStrings #-}
-- Two overlapping readers. Replace one handle at each switch of demand.
module Main where

import Control.Concurrent (forkFinally, newEmptyMVar, putMVar, takeMVar)
import Control.Exception (throwIO)
import Control.Monad (forM_, unless)
import Data.IORef
import qualified Common as C
import Codecs (counterRegistration,businessRegistrations)
import Synaphe.Storage
import Synaphe.Storage.PostgreSQL
import Synaphe.Storage.PostgreSQL.Shadow
import qualified Synaphe.Storage.PostgreSQL.Testing as T
import qualified WorkerDemo
import System.Environment (getArgs)

main :: IO ()
main = do
  [limiter,capText] <- getArgs
  let cap = read capText :: Integer
      roomy = 512*1024*1024
      perHandle = if limiter=="handle" then cap else roomy
      process = if limiter=="handle" then 2*cap else cap
      release = Deployment "rows/18-rotate"
      req = PrefixRequest C.owner C.era release "business/1" (counterRegistration:businessRegistrations)
      backend = registeredBackend (req Original Nothing)
      business = [Run 3,Run 4]
      counters = [Run 1,Run 2]
      open hints = reopenWithSharedCache perHandle hints "" backend Manual
      probe db order = do
        copies <- newIORef (0::Int)
        let tally (T.Copied _ k) = modifyIORef' copies (+k)
            tally _ = pure ()
        forM_ order $ \rid -> do
          answer <- C.get (T.instrument db tally) (NextWork rid)
          unless (answer==(if rid `elem` business then RunComplete else NoWork)) (fail "work")
          total <- T.retainedBytes
          local <- T.cacheEstimate db
          unless (total<=process && local<=perHandle) (fail "budget exceeded")
        readIORef copies
  Right writer <- reopen "" backend Manual
  WorkerDemo.exercise C.owner C.era (storage writer)
    (\t -> advanceTo writer t >>= either (fail.show) pure) (pure (storage writer))
  Right reference <- restoreManifest writer release
  close writer
  True <- configureRecovery roomy process
  Right live <- open counters
  forM_ [8,16,24,64::Int] $ \n -> do
    let repeated = concat . replicate (n `div` 2)
        forward = Run 4 : repeated business ++ repeated counters
        backward = Run 2 : repeated counters ++ repeated business
    Right other <- open business
    done <- newEmptyMVar
    _ <- forkFinally (probe live forward) (putMVar done)
    b <- probe other backward
    a <- takeMVar done >>= either throwIO pure
    charges <- mapM T.cacheEstimate [live,other]
    total <- T.retainedBytes
    unless (sum charges==total) (fail "reservation mismatch")
    forM_ [live,other] $ \h -> do
      Right current <- restoreManifest h release
      unless (reference==current) (fail "altered history")
    putStrLn (unwords ["ROTATE",limiter,show n,show a,show b,show charges,show process])
    close other
  close live
  0 <- T.retainedBytes
  pure ()
