{-# LANGUAGE OverloadedStrings #-}
-- Executable expectations for any future checkpoint. No checkpoint is read.
module Main where
import Control.Monad (unless)
import qualified Data.Binary as Bin
import Data.IORef
import qualified Synaphe as S
import System.Environment (getArgs)
import Synaphe.Storage
import Synaphe.Storage.Backend (Backend(..))
import Synaphe.Storage.Program
import Synaphe.Storage.PostgreSQL
import qualified Synaphe.Worker as W
import StoragePrograms
import qualified Approval as A
import qualified WorkerDemo
import qualified Common as C

owner :: Authority
owner=Authority "bookshop-and-press"
era :: Epoch
era=Epoch 1
cfg :: Backend
cfg=Backend owner era programs
new :: IO PostgreSQL
new=do
  Right () <- installSchema ""
  Right db <- initialize "" cfg Manual 4
  pure db

handover :: PostgreSQL -> Backend -> IO PostgreSQL
handover h b=do
  let d=Deployment "demo-v1"
  Right (point,plan) <- prepareStop h d
  Right () <- takeOfflinePrepared plan point
  Right permit <- verifyOffline "" b Manual d point
  Right token <- activate permit (ActivationId "business-handover")
  Left Fenced <- discover (storage h) Nothing 1
  Right db <- openActivated "" b Manual d token
  pure db

issue :: PostgreSQL -> String -> Command a -> IO a
issue db ident cmd=do
  Applied value <- submit (storage db) (Request owner era (OpId ident) cmd)
  pure value

seed :: S.Time -> IO ()
seed t=do
  db <- new
  serial <- newIORef (0::Int)
  let fresh=atomicModifyIORef' serial (\n -> (n+1,OpId ("auto/"++show n)))
      host=W.Host (pure . W.ReceiverCurrent) (storage db) owner era (Worker "Alice") (Duration 2) fresh (const (pure ()))
            (const (pure W.DrainFirst)) id callback
      callback info=do
        let OperationKey _ r k=dispatchKey info
        Inserted _ <- issue db "model" (Admit (Envelope r (Message "press" "model" "7") (Reply k) (putEvent ai A.fakeModel)))
        pure Delivered
  Created r <- issue db "ai" (StartOrLoad (identify ai A.draft))
  W.Published (Saved (Accepted _)) <- W.serviceOne host r
  W.Dispatched _ Delivered RecordedOutcome <- W.serviceOne host r
  W.Published (Saved (Accepted _)) <- W.serviceOne host r
  Right () <- advanceTo db t
  let env=Envelope r (Message "press" "dashboard" "owner") (LiveSignal A.decisionSlot) (putEvent ai (A.Approved A.Owner A.example))
  Inserted (Position at _) <- issue db "decision" (Admit env)
  unless (at==t) (fail "mail stamp")
  Right () <- advanceTo db 6
  Stale <- issue db "non-turn" (Local r (Rev 999) (Claim (S.Label "missing")))
  close db

resume :: S.Time -> IO ()
resume t=do
  Right db <- reopen "" cfg Manual
  let r=Run 1
  v <- C.get db (ByRun r)
  unless (clockFloor v==6) (fail "receipt floor")
  Just p@(Plan _ _ _ winner _) <- C.get db (NextPlan r)
  Saved (Accepted (Turn _ tick _ _)) <- issue db "publish" (Publish p)
  case (t,winner,tick) of
    (4,Mail _ (Position 4 _),4) -> do
      Saved (Accepted (Turn _ _ _ (Just _))) <- issue db "claim" (Local r (Rev 4) (Claim (S.Label "tool")))
      img <- C.get db (ByRun r)
      [grant] <- pure [g | Job _ body (S.Policy S.MustResolve S.NoRepeat) (S.Before 9) _ _ <- relay img, Right g <- [readTool body]]
      unless (A.issuedAt grant==4 && A.validUntil grant==9) (fail "authorization drift")
      putStrLn "AI floor 6, mail 4 wins, grant 4..9, NoRepeat preserved."
    (5,Due _ 5,5) -> do
      Completed result <- status <$> C.get db (ByRun r)
      unless (result==putResult ai A.ExpiredApproval) (fail "deadline")
      putStrLn "AI floor 6, mail 5 ties, timer wins, approval expires."
    _ -> fail "winner"
  close db

main :: IO ()
main=getArgs >>= \args -> case args of
  ["seed",t] -> seed (read t)
  ["resume",t] -> resume (read t)
  ["grant",path] -> do
    db <- C.new
    C.createRun db 1
    Saved (Accepted (Turn _ _ _ (Just x))) <- C.write db "claim" (Local (Run 1) (Rev 0) (Claim (S.Label "task")))
    Right grant <- C.write db "lease" (Acquire (Run 1) x (Worker "Alice") (Duration 5))
    Bin.encodeFile path grant
    close db
  ["begin",mode,path] -> do
    g <- Bin.decodeFile path
    db <- C.fresh
    if mode=="restart" then do
      Right _ <- C.write db "begin" (Begin g)
      putStrLn "GRANT same lifetime: fresh Begin succeeded."
    else do
      live <- handover db C.cfg
      Aborted Fenced <- submit (storage live) (C.req "begin" (Begin g))
      Right NotObserved <- observe (storage live) (Outcome (C.req "begin" (Begin g)))
      close live
      putStrLn "GRANT same original rows plus handover: fresh Begin fenced."
    close db
  ["business"] -> do
    db <- new
    target <- newIORef []
    let restart=do
          h <- handover db cfg
          writeIORef target [h]
          pure (storage h)
    WorkerDemo.exercise owner era (storage db) (\t -> advanceTo db t >>= either (fail.show) pure) restart
    readIORef target >>= mapM_ close
    close db
    Right cold <- reopen "" cfg Manual
    close cold
  _ -> fail "arguments"
