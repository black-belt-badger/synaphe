-- Both examples use the public host protocol, including the first reply.
-- A lost response means we deliberately discard it and reopen the same run.
module InboxDemo (Loss(..), ai, fx, demo, review, deliver, drainFixture, submit, decisionKey, control) where

import Control.Monad (forM_, unless, void)
import Data.IORef
import qualified Approval as A
import qualified Budget as B
import qualified FX as F
import qualified Publisher as Pub
import qualified Purchasing as P
import qualified Saga as S
import qualified Simulator as Ref
import StartDemo (ApprovalHost, Host, editor, shop, right, orderInputs)
import Synaphe
import Synaphe.Deterministic
import Synaphe.Runtime

control :: (Eq e,Show err) => Host i s e a err r -> Command e -> IO (Commit err r)
control store cmd = readView store >>= right . flip propose cmd >>= commit

-- Test/demo convenience only. Production loops choose a work budget.
drainFixture :: Eq e => Host i s e a err r -> IO (Either (Error err) [(Trigger,Resolution err r)])
drainFixture store = loop (32 :: Int) []
  where
    loop 0 _ = fail "fixture exceeded worker budget"
    loop n acc = do
      progress <- driveOne store
      case progress of
        Idle -> pure (Right (reverse acc))
        Advanced k value -> loop (n-1) ((k,value):acc)
        Aborted _ -> fail "unexpected abort"
        Paused _ -> fail "unexpected uncertainty"
        Contended -> loop (n-1) acc
        SchedulerError err -> pure (Left err)
        DispatchReady _ -> fail "fixture needs a relay"

-- Admit the observation before acknowledging transport. A receiver must
-- still retain evidence for a crash after execution but before admission.
deliver :: (Eq e,Show err) => Host i s e a err r -> MessageKey -> (a -> IO e) -> IO (Incoming e)
deliver store key execute = do
  [(target,_)] <- ready . inspect <$> readView store
  Saved (Receipt _ Continuing (Just x)) <- control store (Claim target)
  lease <- acquire store (Worker "relay") x 3 >>= right
  result <- newIORef Nothing
  Recorded <- dispatch lease $ \d -> do
    event <- execute (payload d)
    answer <- admit store key (ReplyTo (deliveryKey d) event)
    let accepted = writeIORef result (Just event) >> pure Accepted
    case answer of
      Fresh _ -> accepted
      PendingAt _ -> accepted
      Processed _ _ -> accepted
      _ -> pure Unknown
  Just event <- readIORef result
  pure (ReplyTo target event)

submit :: (Eq e,Show err) => Host i s e a err r -> MessageKey -> Incoming e -> IO (Receipt err r)
submit store key msg = do
  admission <- admit store key msg
  case admission of
    WrongRun -> fail "wrong destination"
    KeyConflict -> fail "changed message binding"
    _ -> do
      Reached result <- driveUntil store 20 (Message key)
      right result

decisionKey :: MessageKey
decisionKey = MessageKey "press" "dashboard" "7"

review :: IO (Registry A.Publication A.Fault ApprovalHost,ApprovalHost,EffectId)
review = do
  directory <- editor
  Created rid store <- startOrLoad directory 0 A.draft >>= right
  model <- deliver store (MessageKey "press" "model" "7") (const (pure A.fakeModel))
  Receipt 3 Continuing Nothing <- submit store (MessageKey "press" "model" "7") model
  pure (directory,store,EffectId rid A.decisionSlot)

-- An approval can arrive before the deadline even if processing is delayed.
ai :: Time -> Time -> IO (Time,A.Result,Int)
ai arrival wake = do
  (directory,original,slot) <- review
  let decide target = admitSignal target decisionKey slot (A.Approved A.Owner A.example)
  True <- tick original arrival
  void (decide original)   -- Admission response lost.
  Loaded _ store <- startOrLoad directory wake A.draft >>= right
  True <- tick store wake
  PendingAt pos <- decide store
  Just (_,plan) <- readView store >>= right . nextTurn
  void (commit plan)                     -- First turn response lost too.
  Loaded _ resumed <- startOrLoad directory wake A.draft >>= right
  Reached decision <- driveUntil resumed 20 (Message decisionKey)
  Processed same result <- decide resumed
  unless (same == pos && result == decision) (fail "approval receipt changed")
  _ <- drainFixture resumed >>= right
  ledger <- newIORef Pub.empty
  v <- readView resumed
  case status (inspect v) of
    Waiting (A.Authorized grant) -> do
      unless (A.issuedAt grant == arrival && A.validUntil grant == arrival + 5)
        (fail "authorization used worker time")
      report <- deliver resumed (MessageKey "press" "publisher" "publication-42") $ \action -> do
        A.RunTool auth <- pure action
        (updated,proof) <- readIORef ledger >>= right . Pub.publish wake auth
        writeIORef ledger updated
        pure (A.Reported proof)
      Receipt _ (Completed A.Done) Nothing <-
        submit resumed (MessageKey "press" "publisher" "publication-42") report
      pure ()
    Finished _ -> pure ()
    _ -> fail "review did not settle"
  final <- readView resumed
  Finished outcome <- pure (status (inspect final))
  restored <- right (restore A.workflow (journal final))
  unless (snapshot restored == inspect final && null (outbox final)) (fail "AI replay mismatch")
  count <- Pub.writes <$> readIORef ledger
  pure (admittedAt pos,outcome,count)

data Loss = BeforeCommit | AfterCommit | InFlight | AfterBooking
  deriving (Bounded,Enum,Eq,Show)

fx :: Loss -> IO (Integer,Integer,S.Phase,Int,Integer)
fx loss = do
  (purchase,_,_) <- orderInputs
  registry <- shop
  Created _ original <- startOrLoad registry 5 purchase >>= right
  ((bankA,bankB),(s,_),(other,_)) <- right (Ref.prepare Ref.Printer)
  bank <- newIORef bankB
  budget <- right (B.open 200000) >>= newIORef
  bookings <- newIORef (0 :: Int)
  let change action = do
        S.Change cmd <- pure action
        case cmd of
          B.Book _ -> modifyIORef' bookings (+1)
          _ -> pure ()
        old <- readIORef budget
        (updated,receipt) <- right (B.apply (B.version old) cmd old)
        writeIORef budget updated
        pure (S.BudgetReply receipt)
      trade action = do
        S.Submit order <- pure action
        (updated,report@(F.Filled _ _)) <- readIORef bank >>= right . F.execute (F.Tick 6) order
        writeIORef bank updated
        pure (S.BankReply report)
      key = MessageKey "shop" "bank-B" "exec-7"
      reload = do
        Loaded _ same <- startOrLoad registry 10 purchase >>= right
        pure same
  reserve <- deliver original (MessageKey "shop" "budget" "reserve") change
  Receipt 3 Continuing Nothing <- submit original (MessageKey "shop" "budget" "reserve") reserve
  True <- tick original 6
  fill <- deliver original key trade
  PendingAt (Position 6 2) <- admit original key fill
  Just (Message _,first) <- readView original >>= right . nextTurn
  case loss of
    BeforeCommit -> pure ()      -- Never reached the store.
    InFlight -> pure ()          -- A delayed worker still owns the proposal.
    _ -> void (commit first)     -- Applied, but no response observed.
  store <- reload
  -- The order timeout at 9 must lose to the fill admitted at 6.
  True <- tick store 10
  whenPending <- lookupReceipt store (Message key)
  unless (case loss of
    BeforeCommit -> whenPending == Nothing
    InFlight -> whenPending == Nothing
    _ -> whenPending == Just (Right (Receipt 6 Continuing Nothing)))
    (fail "torn fill commit")
  case loss of
    AfterBooking -> pure ()
    _ -> do
      Reached (Right (Receipt 6 Continuing Nothing)) <- driveUntil store 20 (Message key)
      pure ()
  [(finish,S.Change (B.Book _))] <- ready . inspect <$> readView store
  -- Booking gets a turn before fresh duplicate reports, even with no empty inbox.
  Right _ <- requestDispatch store KeepOpen finish 1
  let lateKey = MessageKey "shop" "bank-B" "late-copy"
  Fresh _ <- admit store lateKey fill
  DispatchReady _ <- driveOne store
  confirmation <- deliver store (MessageKey "shop" "budget" "book") change
  Receipt _ (Completed S.Purchased) Nothing <-
    submit store (MessageKey "shop" "budget" "book") confirmation
  case loss of
    InFlight -> do
      Reload <- commit first
      pure ()
    _ -> pure ()
  again <- reload
  Reached (Right saved) <- driveUntil again 20 (Message key)
  Processed (Position 6 2) (Right duplicate) <- admit again key fill
  final <- readView again
  Finished outcome <- pure (status (inspect final))
  restored <- right (restore P.purchase (journal final))
  let History _ _ _ _ _ turns = journal final
      claimed = [k | Turn _ (At _ (Claim k)) _ _ <- turns, k == finish]
  unless (saved == Receipt 6 Continuing Nothing && duplicate == saved &&
          claimed == [finish] && null (outbox final) && snapshot restored == inspect final)
    (fail "booking duplication, replay or receipt drift")
  count <- readIORef bookings
  actualBank <- readIORef bank
  unless (Ref.effects (bankA,actualBank) [s,other] == 1) (fail "unexpected trade count")
  spent <- B.spent <$> readIORef budget
  pure (toInteger (committedRevision saved),toInteger (revision (inspect final)),outcome,count,spent)

demo :: IO ()
demo = do
  putStrLn "AI / admission and wake / (first admission, outcome, publications)"
  forM_ [(4,6),(5,5),(5,6),(6,6),(4,9)] $ \(at,wake) -> do
    result <- ai at wake
    putStrLn ("AI " ++ show (at,wake) ++ "  " ++ show result)
  putStrLn "FX / (fill revision, current revision, outcome, bookings, USD cents)"
  forM_ [minBound..maxBound] $ \loss -> do
    result <- fx loss
    putStrLn ("FX " ++ show loss ++ "  " ++ show result)
