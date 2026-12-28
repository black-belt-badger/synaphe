{-# LANGUAGE GADTs, OverloadedStrings #-}
-- A single worker run across a real provider switch. Only the model is local.
module Main where

import Control.Concurrent (forkFinally, newEmptyMVar, putMVar, takeMVar)
import Control.Exception (bracket, throwIO)
import Control.Monad (forM_, replicateM, unless, when)
import qualified Data.Binary as Bin
import qualified Data.ByteString.Lazy as BL
import Data.IORef
import qualified Database.PostgreSQL.Simple as Q
import System.Environment (getArgs, setEnv)
import System.Exit (ExitCode(..))
import System.IO (BufferMode(..), hSetBuffering, stdout)
import System.Process (readProcessWithExitCode)
import qualified Approval as A
import qualified Budget as B
import qualified Common as C
import qualified Counter
import qualified EffectOwner as Owner
import qualified FX as F
import qualified Publisher as P
import qualified Saga as S
import StartDemo (orderInputs, right)
import StoragePrograms
import Synaphe (Label(..))
import Synaphe.Storage
import Synaphe.Storage.Program
import Synaphe.Storage.PostgreSQL
import Synaphe.Storage.PostgreSQL.Shadow
import qualified Synaphe.Storage.PostgreSQL.Testing as T
import qualified Synaphe.Worker as W
import Codecs (counterRegistration, businessRegistrations)

-- Vary the length of message identities as well as history lengths.
seed :: PostgreSQL -> Int -> Int -> IO Run
seed db j turnCount = do
  let key suffix = "traffic/" ++ show j ++ "/" ++ suffix
  Created rid <- C.write db (key "start") (StartOrLoad (identify (Counter.spec (-1)) (fromIntegral j)))
  forM_ [0..turnCount-1] $ \i -> do
    let label = show i
        msg = C.message rid (key (label ++ replicate (i*i `mod` 317) 'x')) True label
    Inserted _ <- C.write db (key ("admit" ++ label)) (Admit msg)
    Just plan <- C.get db (NextPlan rid)
    Saved (Accepted _) <- C.write db (key ("publish" ++ label)) (Publish plan)
    pure ()
  pure rid

counterCharge :: IO Integer
counterCharge = bracket (Q.connectPostgreSQL "") Q.close $ \c -> do
  [Q.Only size] <- Q.query_ c
    "SELECT sum(bytes)::bigint FROM (SELECT greatest(320*count(*),sum(octet_length(body)))*8 AS bytes FROM synaphe08.receipt WHERE rid>2 GROUP BY rid) t"
  pure (toInteger (size::Int))

-- Each handle competes for the same process allocation. Read-only traffic
-- must never change decisions, including an isolated cold business read.
rotate :: Integer -> [Run] -> PostgreSQL -> IO ()
rotate limit counters live = do
  copied <- newIORef (0::Int)
  let tally (T.Copied _ k) = modifyIORef' copied (+k)
      tally _ = pure ()
      readOne rid = do
        writeIORef copied 0
        answer <- C.get (T.instrument live tally) (NextWork rid)
        unless (answer == if rid `elem` counters then NoWork else RunComplete) (fail "work")
        usage <- T.retainedBytes
        unless (usage<=limit) (fail "process cache exceeded")
        readIORef copied
      readPhase ids = replicateM 32 (mapM readOne ids)
  _ <- readOne (Run 1)
  _ <- readPhase counters
  _ <- readPhase [Run 1,Run 2]
  _ <- readPhase counters
  Right (Page [] Nothing Nothing) <- discover (storage live) Nothing 10
  pure ()

checkPlan :: String -> String -> IORef Int -> Storage IO -> Storage IO
checkPlan tick mode count store = store {submit=check}
  where
    check :: Request a -> IO (Write a)
    check req@(Request _ _ _ command) = do
      case command of
        Publish plan@(Plan rid _ _ _ _) -> do
          n <- atomicModifyIORef' count (\i -> (i+1,i))
          let family = if rid==Run 1 then "AI" else "FX"
              name = if tick=="8" then "golden-"++mode++"-"++family
                     else tick++"-"++mode++"-"++show n
          expected <- readFile name
          unless (expected==show (Just plan)++"\n") (fail ("plan changed "++name))
        _ -> pure ()
      submit store req

main :: IO ()
main = do
  hSetBuffering stdout LineBuffering
  [tick,mode,pressure,width,receiverPath] <- getArgs
  let release = mode `elem` ["release","both"]
      refuse = mode `elem` ["refuse","both"]
      a = C.owner
      e = C.era
      deployment = Deployment "rows/18"
      rotation = ActivationId "handoff"
      catalog = [("coupled/1",counterRegistration:businessRegistrations)]
  Right cfg <- pure (registeredRequest catalog a e deployment "coupled/1")
  Left Incompatible <- pure (registeredRequest catalog a e deployment "changed")
  let backend = registeredBackend (cfg Original Nothing)
  Right () <- installSchema ""
  Right db <- initialize "" backend Manual (read width)
  let first = storage db
      advance t = advanceTo db t >>= either (fail.show) pure
  bookings <- newIORef []
  tools <- newIORef []
  orders <- newIORef (0::Int)
  serial <- newIORef (0::Int)
  intents <- newIORef []
  replyAt <- newIORef (fail "missing clock")
  let fresh = atomicModifyIORef' serial (\n -> (n+1,OpId ("host/"++show n)))
      keep saved = modifyIORef' intents (W.savedBytes saved :)
      host store name = h
        where
          h = W.Host (pure . W.ReceiverCurrent) store a e (Worker name) (Duration 2) fresh keep
                (const (pure W.DrainFirst)) id (receiver h)
      apply :: W.Host -> Command x -> IO x
      apply h cmd = do
        key <- fresh
        Applied answer <- submit (W.retained h) (Request a e key cmd)
        pure answer
      reply h r k tenant src key body = do
        Inserted _ <- apply h (Admit (Envelope r (Message tenant src key) (Reply k) body))
        pure Delivered
      receiver h info = do
        let key@(OperationKey _ r k@(Label label)) = dispatchKey info
            body = dispatchAction info
        case label of
          "model" -> reply h r k "press" "model" "7" (putEvent ai A.fakeModel)
          "tool" -> do
            let packet = (key,body)
            Owner.register packet
            _ <- Owner.receive (if refuse then "settle" else "tool") "ok" packet
            modifyIORef' tools (packet:)
            pure Unknown
          "reserve" -> do
            Owner.register (key,body)
            answer <- Owner.receive label "ok" (key,body)
            reply h r k "shop" "budget" label answer
          "order" -> do
            S.Submit (F.Order _ (F.Quote _ _ _ expiry)) <- right (readAction body)
            when release (Owner.advanceClock expiry)
            Owner.register (key,body)
            modifyIORef' orders (+1)
            answer <- Owner.receive label "ok" (key,body)
            reply h r k "shop" "bank-B" "exec-7" answer
          "finish" -> do
            let packet = (key,body)
            prior <- readIORef bookings
            modifyIORef' bookings (packet:)
            if null prior then do
              Owner.register packet
              (ExitFailure (-9),"",_) <- readProcessWithExitCode receiverPath
                ["receiver","finish","after"] (show (BL.unpack (Bin.encode packet)))
              pure Unknown
            else do
              Just original <- Owner.lookupFinal packet
              duplicate <- Owner.receive "finish" "ok" packet
              unless (original==duplicate) (fail "changed finish decision")
              readIORef replyAt >>= id
              reply h r k "shop" "budget" label original
          _ -> fail "unknown dispatch"
      startHost = host first "Alice"
      step = W.serviceOne startHost
      accepted run = do
        W.Published (Saved (Accepted t)) <- step run
        pure t
      exchange r = do
        _ <- accepted r
        W.Dispatched _ Delivered RecordedOutcome <- step r
        accepted r
      ambiguous r = do
        _ <- accepted r
        W.Dispatched _ Unknown Unconfirmed <- step r
        pure ()
  Created aiRun <- apply startHost (StartOrLoad (identify ai A.draft))
  Loaded same <- apply startHost (StartOrLoad (identify ai A.draft))
  unless (same == aiRun) (fail "duplicate AI workflow")
  _ <- exchange aiRun
  let decision who key = Envelope aiRun (Message "press" "dashboard" key)
                           (LiveSignal A.decisionSlot) (putEvent ai (A.Approved who A.example))
  Inserted _ <- apply startHost (Admit (decision A.Guest "guest"))
  W.Published (Saved (Rejected _)) <- step aiRun
  advance 4
  Inserted (Position 4 _) <- apply startHost (Admit (decision A.Owner "owner"))
  advance 5
  (p,alias,_) <- orderInputs
  Created fxRun <- apply startHost (StartOrLoad (identify fx p))
  Owned <- apply startHost (StartOrLoad (identify fx alias))
  _ <- exchange fxRun
  advance 6
  Turn _ 4 _ _ <- accepted aiRun
  ambiguous aiRun
  Turn (Rev 6) _ _ _ <- exchange fxRun
  ambiguous fxRun
  advance 8
  counters <- sequence [seed db 3 32, seed db 4 21]
  cap <- counterCharge
  let roomy = 512*1024*1024
      handleCap = if pressure=="handle" then cap else roomy
      processCap = if pressure=="process" then cap else roomy
  Right (point,plan) <- prepareStop db deployment
  Right () <- takeOfflinePrepared plan point
  close db
  putStrLn "PENDING finish"
  getLine >>= setEnv "SYNAPHE_EFFECT_DSN"
  getLine >>= setEnv "SYNAPHE_EFFECT_LEDGER"
  getLine >>= setEnv "SYNAPHE_EFFECT_OWNER"
  Right permit <- verifyOffline "" backend Manual deployment point
  Right token <- activate permit rotation
  True <- configureRecovery roomy processCap
  let open hints = openActivatedWithSharedCache handleCap hints "" backend Manual deployment token
  Left Incompatible <- openActivatedWithSharedCache handleCap counters "" backend Manual (Deployment "other") token
  Right live <- open counters
  writeIORef replyAt (advanceTo live (read tick) >>= either (fail.show) pure)
  copied <- newIORef (0::Int)
  let tally (T.Copied _ k) = modifyIORef' copied (+k)
      tally _ = pure ()
  count <- newIORef (39::Int)
  let store = checkPlan tick mode count (storage (T.instrument live tally))
      next = host store "Bob"
  Right pump <- W.newPump next 8
  W.Slice found _ True Nothing <- W.runSlice pump (W.Budget 8 5000000)
  Just (W.Investigate _) <- pure (lookup aiRun found)
  Just (W.Dispatched _ Delivered outcome) <- pure (lookup fxRun found)
  unless (outcome==(if tick=="10" then LostAuthority else RecordedOutcome)) (fail "finish status")
  [tool] <- readIORef tools
  Just original <- Owner.lookupFinal tool
  Delivered <- reply next aiRun (Label "tool") "press" "publisher" "42" original
  W.Slice completed _ True Nothing <- W.runSlice pump (W.Budget 8 5000000)
  Just (W.Published (Saved (Accepted (Turn (Rev 9) _ _ _)))) <- pure (lookup fxRun completed)
  Just (W.Published (Saved (Accepted _))) <- pure (lookup aiRun completed)
  when (tick/="8") $ do
    W.Slice extra _ True Nothing <- W.runSlice pump (W.Budget 8 5000000)
    Just (W.Published (Saved (Accepted _))) <- pure (lookup aiRun extra)
    pure ()
  Right (Found Image{status=Completed result,obligations=[]}) <- observe store (ByRun aiRun)
  Right (Found Image{status=Completed bought,obligations=[]}) <- observe store (ByRun fxRun)
  (actual,2) <- Owner.budget
  (ledger,1) <- Owner.publisher
  P.Final originalProof <- right (P.inspectKey A.example ledger)
  [second,firstPacket] <- readIORef bookings
  1 <- readIORef orders
  unless (firstPacket==second && B.version actual==2 && B.spent actual==(if release then 0 else 110300)
          && original==putEvent ai (A.Reported originalProof) && P.writes ledger==(if refuse then 0 else 1)
          && result==putResult ai (if refuse then A.ExecutionExcluded else A.Done)
          && bought==putResult fx (if release then S.Returned else S.Purchased)) (fail "worker outcome")
  saved <- readIORef intents
  end <- readIORef count
  unless (length saved==end && end==(if tick=="8" then 41 else 42)) (fail "receipt count")
  forM_ saved $ \bytes -> do
    item <- right (W.readSaved bytes)
    Right (Found _) <- W.resolve store item
    pure ()
  debt <- readIORef copied
  retained <- T.cacheEstimate live
  unless (debt>0 && retained<=cap) (fail "missing pressure")
  Right terminal <- restoreManifest live deployment
  rotate cap counters live
  Right other <- open [aiRun,fxRun]
  done <- newEmptyMVar
  _ <- forkFinally (rotate processCap counters live) (putMVar done)
  rotate processCap counters other
  takeMVar done >>= either throwIO pure
  forM_ [live,other] $ \h -> do
    Right after <- restoreManifest h deployment
    unless (after==terminal) (fail "receipt drift")
    close h
  0 <- T.retainedBytes
  putStrLn (unwords ["PASS coupled",mode,tick,pressure,width,"FX cents",show (B.spent actual),
    "bookings 2 order 1 AI dispatch 1 publications",show (P.writes ledger),"finish",show outcome,
    "intents",show end,"copied",show debt,"counter cap",show cap])
