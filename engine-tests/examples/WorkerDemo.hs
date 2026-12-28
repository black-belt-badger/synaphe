-- | All decisions, grant continuations and resolution go through the public
-- worker interface. Receiver state and retained intent live outside the port.
module WorkerDemo (demo,exercise,exerciseObserved) where

import Control.Monad (unless)
import Data.IORef
import qualified Approval as A
import qualified Budget as B
import qualified FX as F
import qualified Publisher as P
import qualified Saga as S
import qualified Simulator as Ref
import StartDemo (orderInputs,right)
import StoragePrograms
import Synaphe (Label(..),Time)
import Synaphe.Storage
import qualified Synaphe.Storage.Memory as M
import Synaphe.Storage.Program
import qualified Synaphe.Worker as W

demo :: IO ()
demo = do
  let a = Authority "bookshop-and-press"
      e = Epoch 1
  db <- M.newMemory a e programs
  let restart = do
        bytes <- M.freeze db >>= right
        M.storage <$> (M.reopen a e programs bytes >>= right)
  exercise a e (M.storage db) (\t -> M.advanceTo db t >>= right) restart

-- The two external ledgers and the host journal survive a storage restart
-- in this fixture. A production integration must persist them independently.
exercise :: Authority -> Epoch -> Storage IO -> (Time -> IO ()) -> IO (Storage IO) -> IO ()
exercise a e first advance restart = exerciseObserved (const (pure ())) a e first advance (const restart)

-- Optional measurement hooks on the checked example, outside workflow code.
exerciseObserved :: (String -> IO ()) -> Authority -> Epoch -> Storage IO -> (Time -> IO ()) -> ([Run] -> IO (Storage IO)) -> IO ()
exerciseObserved mark a e first advance restart = do
  budget <- right (B.open 200000) >>= newIORef
  ledger <- newIORef P.empty
  bookings <- newIORef []
  tools <- newIORef (0::Int)
  orders <- newIORef (0::Int)
  serial <- newIORef (0::Int)
  intents <- newIORef []
  ((_,bank),_,_) <- right (Ref.prepare Ref.Printer)
  let fresh = atomicModifyIORef' serial (\n -> (n+1,OpId ("host/"++show n)))
      keep saved = modifyIORef' intents (W.savedBytes saved :)
      host store name = h
        where
          h = W.Host (pure . W.ReceiverCurrent) store a e (Worker name) (Duration 2) fresh keep
                (const (pure W.DrainFirst)) id (receiver h)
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
            grant <- right (readTool body)
            unless (A.issuedAt grant == 4 && A.validUntil grant == 9) (fail "authorization drift")
            old <- readIORef ledger
            (updated,_) <- right (P.publish 6 grant old)
            writeIORef ledger updated
            modifyIORef' tools (+1)
            pure Unknown
          _ -> do
            action <- right (readAction body)
            case action of
              S.Change cmd -> do
                b <- readIORef budget
                (updated,answer) <- right (B.apply (B.version b) cmd b)
                writeIORef budget updated
                let respond = reply h r k "shop" "budget" label (putEvent fx (S.BudgetReply answer))
                case cmd of
                  B.Book _ -> do
                    prior <- readIORef bookings
                    modifyIORef' bookings (key:)
                    if null prior then pure Unknown else respond
                  _ -> respond
              S.Submit order -> do
                modifyIORef' orders (+1)
                (_,report@(F.Filled _ _)) <- right (F.execute (F.Tick 6) order bank)
                reply h r k "shop" "bank-B" "exec-7" (putEvent fx (S.BankReply report))
              _ -> fail "unexpected inquiry"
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
  store <- restart [aiRun,fxRun]
  let next = host store "Bob"
  -- A fresh worker discovers both obligations. The bank budget accepts
  -- repeats by key, the publication workflow requires receiver inspection.
  Right pump <- W.newPump next 8
  W.Slice found _ True Nothing <- W.runSlice pump (W.Budget 8 5000000)
  Just (W.Investigate _) <- pure (lookup aiRun found)
  Just (W.Dispatched _ Delivered RecordedOutcome) <- pure (lookup fxRun found)
  mark "FirstSlice"
  P.Final proof <- readIORef ledger >>= right . P.inspectKey A.example
  Delivered <- reply next aiRun (Label "tool") "press" "publisher" "42" (putEvent ai (A.Reported proof))
  W.Slice completed _ True Nothing <- W.runSlice pump (W.Budget 8 5000000)
  Just (W.Published (Saved (Accepted (Turn (Rev 9) _ _ _)))) <- pure (lookup fxRun completed)
  Just (W.Published (Saved (Accepted _))) <- pure (lookup aiRun completed)
  mark "AcceptedTurns"
  Right (Found Image{status=Completed result,obligations=[]}) <- observe store (ByRun aiRun)
  Right (Found Image{status=Completed bought,obligations=[]}) <- observe store (ByRun fxRun)
  actual <- readIORef budget
  [secondKey,firstKey] <- readIORef bookings
  1 <- readIORef orders
  1 <- readIORef tools
  1 <- P.writes <$> readIORef ledger
  unless (firstKey==secondKey && B.spent actual==110300 && B.version actual==2 &&
          result==putResult ai A.Done && bought==putResult fx S.Purchased) (fail "worker outcome")
  mark "ConfirmedFXAI"
  saved <- readIORef intents
  mapM_ (\bytes -> do
    item <- right (W.readSaved bytes)
    Right (Found _) <- W.resolve store item
    pure ()) saved
  putStrLn ("Worker FX Purchased, one order, two booking calls, one charge of 110300 cents. AI Done, one publication, no resend. Recovered "++show (length saved)++" intents.")
