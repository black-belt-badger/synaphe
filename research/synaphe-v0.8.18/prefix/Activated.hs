{-# LANGUAGE OverloadedStrings #-}
module Main where
import Control.Monad (unless)
import qualified Data.Binary as Bin
import qualified Data.ByteString as B
import Data.IORef
import qualified Common as C
import Codecs (businessRegistrations,fixtureRegistration)
import qualified WorkerDemo
import StoragePrograms (programs)
import qualified Synaphe as S
import Synaphe.Storage
import Synaphe.Storage.Backend (Backend(..))
import Synaphe.Storage.PostgreSQL
import qualified Synaphe.Storage.PostgreSQL.Shadow as Sh
import System.Environment (getArgs)

release :: Deployment
release=Deployment "activation-lab-0.8.12"
requestId :: ActivationId
requestId=ActivationId "rotate-once"
biz :: Backend
biz=Backend C.owner C.era programs

request :: Sh.LifetimeScope -> Sh.PrefixRequest
request scope = Sh.PrefixRequest C.owner C.era release "fixture/1" [fixtureRegistration] scope Nothing

business :: Sh.LifetimeScope -> Sh.PrefixRequest
business scope = Sh.PrefixRequest C.owner C.era release "business/1" businessRegistrations scope Nothing

save :: Sh.PrefixRequest -> FilePath -> IO ()
save config path=do
  Right p <- Sh.capturePrefix "" Manual config "dbname=shadow"
  B.writeFile path (Sh.pinBytes p)

rotate :: PostgreSQL -> Backend -> IO (ServingLifetime,PostgreSQL)
rotate db backend=do
  Right (point,plan) <- prepareStop db release
  B.writeFile "required" (manifestBytes point)
  Right () <- takeOfflinePrepared plan point
  Right permit <- verifyOffline "" backend Manual release point
  Right token <- activate permit requestId
  Left Fenced <- checkReady db
  close db
  Right successor <- openActivated "" backend Manual release token
  pure (token,successor)

verify :: Sh.PrefixRequest -> FilePath -> IO (Either Failure Sh.PrefixResult)
verify config path=do
  Right p <- Sh.readPin <$> B.readFile path
  Sh.comparePrefix "" Manual config "dbname=shadow" p

match :: Sh.PrefixRequest -> Sh.PrefixResult -> IO ()
match config wanted=do
  Right p <- Sh.readPin <$> B.readFile "new.pin"
  Right (Sh.PrefixReport actual@(Sh.PrefixAgrees runs _ _) Nothing (Just preview@(Sh.CacheMatched n bytes charge))) <-
    Sh.inspectPrefix (1024*1024*1024) Nothing "" Manual config "dbname=shadow" p
  unless (actual==wanted && runs==n && bytes>0 && charge>=8*bytes) (fail (show (actual,preview)))
  putStrLn ("PINNED "++show wanted++" "++show preview)

main :: IO ()
main = getArgs >>= \args -> case args of
  ["seed"] -> do
    db <- C.new
    Right () <- Sh.installShadow "dbname=shadow"
    C.createRun db 1
    Saved (Accepted (Turn _ _ _ (Just x))) <- C.write db "claim" (Local (Run 1) (Rev 0) (Claim (S.Label "task")))
    Right grant <- C.write db "lease" (Acquire (Run 1) x (Worker "Alice") (Duration 5))
    Bin.encodeFile "grant" grant
    save (request Sh.Original) "old.pin"
    close db
  ["rotate"] -> do
    db <- C.fresh
    (token,live) <- rotate db C.cfg
    let config=request (Sh.Activated token)
    Right (Sh.PrefixMiss Incomplete) <- verify config "old.pin"
    Left Fenced <- verify (request Sh.Original) "old.pin"
    grant <- Bin.decodeFile "grant"
    Aborted Fenced <- submit (storage live) (C.req "begin" (Begin grant))
    Right NotObserved <- observe (storage live) (Outcome (C.req "begin" (Begin grant)))
    save config "new.pin"
    match config (Sh.PrefixAgrees 1 3 0)
    close live
    putStrLn "PASS unchanged receipts, old pin stale, fresh Begin fenced with no receipt"
  ["prior"] -> do
    db <- C.fresh
    grant <- Bin.decodeFile "grant"
    Right _ <- C.write db "begin" (Begin grant)
    close db
    putStrLn "PASS prior activation exposure in isolated old copy only"
  ["reject",what] -> do
    Right required <- readManifest <$> B.readFile "required"
    Right (Active trusted) <- checkActivation "dbname=rotated" C.cfg Manual release required requestId
    let failure=if what=="old" then Fenced else Corrupt
    answer <- verify (request (Sh.Activated trusted)) "new.pin"
    unless (answer==Left failure) (fail (show answer))
    putStrLn ("REJECT "++what++" "++show failure)
  ["business",width] -> do
    Right () <- installSchema ""
    Right () <- Sh.installShadow "dbname=shadow"
    Right db <- initialize "" biz Manual (read width)
    ref <- newIORef []
    let handover=do
          (token,live) <- rotate db biz
          let config=business (Sh.Activated token)
          save config "new.pin"
          match config (Sh.PrefixAgrees 2 34 0)
          writeIORef ref [(token,live)]
          pure (storage live)
    WorkerDemo.exercise C.owner C.era (storage db) (\t -> advanceTo db t >>= either (fail.show) pure) handover
    [(token,live)] <- readIORef ref
    match (business (Sh.Activated token)) (Sh.PrefixAgrees 2 34 7)
    close live
  _ -> fail "arguments"
