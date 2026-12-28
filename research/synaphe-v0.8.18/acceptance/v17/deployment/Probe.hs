{-# LANGUAGE OverloadedStrings #-}
-- A second approved build changes only the entry point label.
module Main where

import Control.Monad (unless, forM_)
import Data.IORef
import qualified Data.ByteString.Char8 as B
import qualified Common as C
import Codecs (businessRegistrations,counterRegistration)
import Synaphe.Storage
import Synaphe.Storage.PostgreSQL
import Synaphe.Storage.PostgreSQL.Shadow
import qualified Synaphe.Storage.PostgreSQL.Testing as T
import qualified BranchDemo
import System.Environment (getArgs,getEnv)
import qualified System.Posix.Env.ByteString as Env

main, other :: IO ()
main = exercise "A"
other = exercise "B"

exercise :: String -> IO ()
exercise label = do
  Just cfg <- Env.getEnv "SYNAPHE_SHADOW_CONFIGURATION"
  release <- Deployment . B.pack <$> getEnv "SYNAPHE_SHADOW_DEPLOYMENT"
  let catalog=[("business/1",businessRegistrations),("business/2",counterRegistration:businessRegistrations)]
  Right req <- pure (registeredRequest catalog C.owner C.era release cfg)
  let backend = registeredBackend (req Original Nothing)
      dest = "dbname=shadow"
      rotation = ActivationId "review16"
      cap = 4096
      runs = [Run 1,Run 2]
      inspect manifest pin = do
        Right (Active token) <- checkActivation "" backend Manual release manifest rotation
        Right terminal <- readManifest <$> B.readFile "terminal"
        Right (PrefixReport (PrefixAgrees 2 34 8) Nothing (Just preview)) <-
          inspectSharedPrefix cap runs (Just 8) "" Manual (req (Activated token) (Just terminal)) dest pin
        Right h <- openActivatedWithSharedCache cap runs "" backend Manual release token
        Right current <- restoreManifest h release
        unless (terminal==current) (fail "terminal")
        debt <- newIORef (0::Int)
        let tally (T.Copied _ k) = modifyIORef' debt (+k)
            tally _ = pure ()
        forM_ runs $ \r -> do
          RunComplete <- C.get (T.instrument h tally) (NextWork r)
          size <- T.cacheEstimate h
          total <- T.retainedBytes
          unless (total==size && size<=cap) (fail "cache limit")
        n <- readIORef debt
        unless (n>0) (fail "expected replay after constrained open")
        close h
        0 <- T.retainedBytes
        putStrLn ("PASS original pin after restart "++show preview++" rows copied "++show n)
  args <- getArgs
  case args of
    ["check","same"] -> do
      Right manifest <- readManifest <$> B.readFile "point"
      Right pin <- readPin <$> B.readFile "pin"
      inspect manifest pin
    ["check","different"] -> do
      Right manifest <- readManifest <$> B.readFile "point"
      Left Incompatible <- checkActivation "" backend Manual release manifest rotation
      putStrLn ("PASS alternate pin rejected by checkActivation "++label++" "++B.unpack cfg)
    ["10",_] -> do
      Right () <- installSchema ""
      Right () <- installShadow dest
      Right db <- initialize "" backend Manual 1
      clock <- newIORef (fail "missing clock")
      final <- newIORef (fail "missing final check" :: IO ())
      let handover ids = do
            unless (ids==runs) (fail "business ids")
            Right (point,plan) <- prepareStop db release
            B.writeFile "point" (manifestBytes point)
            Right () <- takeOfflinePrepared plan point
            Right permit <- verifyOffline "" backend Manual release point
            Right token <- activate permit rotation
            Left Fenced <- checkReady db
            close db
            let scope=Activated token
            Right pin <- capturePrefix "" Manual (req scope Nothing) dest
            B.writeFile "pin" (pinBytes pin)
            forM_ ["new-build","new-configuration"] $ \file -> do
              alternate <- Deployment . B.take 64 <$> B.readFile file
              Left Incompatible <- openActivatedWithSharedCache cap ids "" backend Manual alternate token
              let alternateReq = PrefixRequest C.owner C.era alternate cfg businessRegistrations
              Left Incompatible <- inspectSharedPrefix cap ids Nothing "" Manual (alternateReq scope Nothing) dest pin
              pure ()
            Right live <- openActivatedWithSharedCache cap ids "" backend Manual release token
            writeIORef clock (advanceTo live 10 >>= either (fail.show) pure)
            copied <- newIORef (0::Int)
            let tally (T.Copied _ k) = modifyIORef' copied (+k)
                tally _ = pure ()
            writeIORef final $ do
              Right terminal <- restoreManifest live release
              B.writeFile "terminal" (manifestBytes terminal)
              n <- readIORef copied
              retained <- T.cacheEstimate live
              unless (retained<=cap && n>0) (fail "live limit or missing replay")
              close live
              0 <- T.retainedBytes
              putStrLn ("PASS deployment mismatches held at cut 34, cap 4096, worker copied "++show n)
            pure (storage (T.instrument live tally))
          marker "ReplyClock" = readIORef clock >>= id
          marker _ = pure ()
      BranchDemo.exerciseObserved marker C.owner C.era (storage db)
        (\t -> advanceTo db t >>= either (fail.show) pure) handover
      readIORef final >>= id
    _ -> fail "arguments"
