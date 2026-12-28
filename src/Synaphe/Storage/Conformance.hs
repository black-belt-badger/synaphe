{-# LANGUAGE GADTs, RankNTypes #-}
-- | Run these behavioral laws unchanged against each driver. The factory
-- owns cleanup. Each restart must replace all handles and volatile caches.
module Synaphe.Storage.Conformance
  ( Factory, Driver(..), Loss(..), conformance, fixture ) where

import Control.Concurrent (forkFinally, newEmptyMVar, putMVar, readMVar, takeMVar)
import Control.Exception (throwIO)
import qualified Synaphe.Worker as W
import qualified Data.ByteString as BS
import Control.Monad (forM_,(>=>), forM, replicateM_, unless)
import Data.IORef
import qualified Synaphe as S
import Synaphe.Storage
import Synaphe.Storage.Program

type Factory = forall a. Authority -> Epoch -> [Program] -> (Driver -> IO a) -> IO a

data Loss = BeforeCommit | AfterCommit
data Driver = Driver
  { port :: Storage IO
  , tick :: S.Time -> IO (Either Failure ())
  , interrupt :: forall a. Loss -> Request a -> IO (Write a)
  , restart :: IO Driver
  }

-- Join all workers, propagating child failures. No sleeps or assumptions
-- about which caller gets to the registry first.
race :: [IO a] -> IO [a]
race actions = do
  readyGate <- newEmptyMVar
  startGate <- newEmptyMVar
  results <- forM actions $ \action -> do
    result <- newEmptyMVar
    _ <- forkFinally (putMVar readyGate () >> readMVar startGate >> action) (putMVar result)
    pure result
  replicateM_ (length actions) (takeMVar readyGate)
  putMVar startGate ()
  mapM (takeMVar >=> either throwIO pure) results

auth :: Authority
auth = Authority "law-tests"
epoch :: Epoch
epoch = Epoch 3
task, listener :: S.Label
task = S.Label "task"
listener = S.Label "in"
fixture :: Spec Integer () Bool () String ()
fixture = Spec wf identifyInput (unframe "init") (unframe "event") (frame "event")
            (frame "state") (frame "action") (frame "fault") (frame "result")
  where
    identifyInput i = Start (StartKey "test" "operation" (frame "key" i)) (formatOf fixture) (frame "init" i)
      [Resource "test" "owner" (frame "id" k) | k <- keys i]
    keys :: Integer -> [Integer]
    keys 10 = [100]
    keys 11 = [101,100]
    keys 12 = [101]
    keys _ = []
    policy = S.Policy S.MustResolve S.SameOperationKey
    wf = S.Workflow (S.Definition "limits" 1)
      (\_ _ -> Right (S.Await () [S.Listen listener,S.Request task policy () (S.Before 10) S.NoTimeout]))
      react S.noSettlement (const policy)
    react _ _ (S.Cancelled _ _) = Right (S.Complete ())
    react _ _ (S.Signalled _ False) = Left "rejected"
    react _ _ (S.Answer _ _ True) = Right (S.Complete ())
    react _ _ _ = Right (S.Await () [S.Listen (S.Label "review")])

fresh :: Factory -> (Driver -> IO ()) -> IO ()
fresh factory = factory auth epoch [Program fixture]

req :: String -> Command a -> Request a
req = Request auth epoch . OpId
write :: Driver -> String -> Command a -> IO a
write m key command = do
  Applied answer <- submit (port m) (req key command)
  pure answer
get :: Driver -> Query a -> IO a
get m q = do
  Right (Found value) <- observe (port m) q
  pure value

check :: String -> Bool -> IO ()
check description ok = unless ok (fail description)

lose :: Eq a => Driver -> String -> Command a -> IO (Driver,a)
lose m key cmd = do
  let operation = req key cmd
  InDoubt _ <- interrupt m BeforeCommit operation
  a <- restart m
  Right NotObserved <- observe (port a) (Outcome operation)
  InDoubt _ <- interrupt a AfterCommit operation
  b <- restart a
  result <- get b (Outcome operation)
  Replayed replay <- submit (port b) operation
  check ("lost receipt " ++ key) (result == replay)
  -- Changed arguments or a different command tag with the same operation ID never inherits it.
  let other = req key (StartOrLoad (identify fixture 98))
  BindingConflict <- submit (port b) other
  Right DifferentBinding <- observe (port b) (Outcome other)
  pure (b,result)

message :: Run -> String -> Envelope
message rid k = Envelope rid (Message "test" "client" k) (LiveSignal listener) (putEvent fixture False)

allCuts :: Factory -> IO ()
allCuts factory = fresh factory $ \m -> do
  (a,Created rid) <- lose m "start" (StartOrLoad (identify fixture 1))
  let env = message rid "one"
      first = TimerRef (Limit task) (Rev 0)
      later = TimerRef (Limit task) (Rev 3)
  (b,Inserted pos) <- lose a "mail" (Admit env)
  Just plan <- get b (NextPlan rid)
  (c,Saved (Rejected refused)) <- lose b "publish" (Publish plan)
  Resolved same (Rejected reason) <- get c (MessageStatus env)
  check "negative receipt drift" (same == pos && refused == reason)
  (d,Right original) <- lose c "position" (Reserve rid task KeepOpen (Duration 1))
  (e,Saved (Accepted (Turn (Rev 1) _ _ (Just x)))) <- lose d "claim" (Local rid (Rev 0) (Claim task))
  Scheduled 10 <- get e (TimerStatus rid first)
  (f,Right g) <- lose e "lease" (Acquire rid x (Worker "Alice") (Duration 2))
  (h,Right (Exposure _ (Rev 2) _ _)) <- lose f "begin" (Begin g)
  NoSend (Replayed (Right _)) <- dispatchOnce (port h) auth epoch (OpId "begin") (OpId "finish") g
    (const (fail "recovered start called the receiver"))
  (i,RecordedOutcome) <- lose h "finish" (Finish g Delivered)
  Right sameSlot <- get i (Outcome (req "position" (Reserve rid task KeepOpen (Duration 1))))
  check "lost historical slot" (original == sameSlot)
  BindingConflict <- submit (port i) (req "position" (Reserve rid task KeepOpen (Duration 2)))
  Saved (Accepted (Turn (Rev 3) _ _ (Just _))) <- write i "retry" (Local rid (Rev 2) (Retry x))
  j <- restart i
  Superseded (Rev 2) <- get j (TimerStatus rid first)
  Scheduled 10 <- get j (TimerStatus rid later)
  Created extra <- write j "extra" (StartOrLoad (identify fixture 2))
  (again,Right _) <- lose j "dispatch-position" (ReserveDispatch extra task KeepOpen (Duration 1))
  BindingConflict <- submit (port again) (req "dispatch-position" (Reserve extra task KeepOpen (Duration 1)))
  Right () <- tick again 10
  Left ClockRegression <- tick again 9
  Just fire@(Plan _ _ _ (Due selected 10) _) <- get again (NextPlan rid)
  check "selector picked retired timer" (selected == later)
  Saved (Accepted receipt) <- write again "timeout" (Publish fire)
  end <- restart again
  Fired sameTurn <- get end (TimerStatus rid later)
  Superseded (Rev 2) <- get end (TimerStatus rid first)
  check "timer receipt drift" (sameTurn == receipt)
  putStrLn "Storage: all nine commands passed lost responses before and after commit, including data-only reopens."

competing :: Factory -> IO ()
competing factory = fresh factory $ \m -> do
  let send :: String -> Command a -> IO (Write a)
      send k cmd = submit (port m) (req k cmd)
  starts <- race (replicate 32 (send "start" (StartOrLoad (identify fixture 1))))
  [rid] <- pure [r | Applied (Created r) <- starts]
  check "start duplicate" (length [() | Replayed (Created _) <- starts] == 31)
  Created other <- write m "next" (StartOrLoad (identify fixture 2))
  let env = message rid "key"
      foreignMail = message other "key"
  admissions <- race [send ("mail" ++ show n) (Admit env) | n <- [1..16::Int]]
  [position] <- pure [p | Applied (Inserted p) <- admissions]
  check "admit duplicate" (length [() | Applied (Existing (Pending p)) <- admissions, p == position] == 15)
  Right DifferentBinding <- observe (port m) (MessageStatus foreignMail)
  KeyConflict <- write m "cross" (Admit foreignMail)
  Just plan <- get m (NextPlan rid)
  Right _ <- write m "cut" (Reserve rid task KeepOpen (Duration 1))
  Inserted _ <- write m "tail" (Admit (message rid "tail"))
  results <- race [send k (Publish plan) | k <- ["Alice","Bob"]]
  check "two readers won" (length [() | Applied (Saved (Rejected _)) <- results] == 1 &&
                           length [() | Applied Stale <- results] == 1)
  Nothing <- get m (NextPlan rid)
  Saved (Accepted (Turn _ _ _ (Just x))) <- write m "claim" (Local rid (Rev 0) (Claim task))
  leases <- race [send k (Acquire rid x (Worker k) (Duration 2)) | k <- ["one","two"]]
  [g] <- pure [grant | Applied (Right grant) <- leases]
  calls <- newIORef (0::Int)
  let once = dispatchOnce (port m) auth epoch (OpId "begin") (OpId "ack") g $ \_ -> do
        atomicModifyIORef' calls (\n -> (n+1,()))
        pure Delivered
  outcomes <- race (replicate 32 once)
  1 <- readIORef calls
  check "replayed callback" (length [() | NoSend (Replayed (Right _)) <- outcomes] == 31)
  Just _ <- get m (NextPlan rid)
  Right (Page [Hint first _] (Just cursor) _) <- discover (port m) Nothing 1
  Created third <- write m "third" (StartOrLoad (identify fixture 3))
  Right (Page [Hint second _] Nothing _) <- discover (port m) (Just cursor) 1
  check "unstable pagination" (first == rid && second == other && third /= second)
  Left InvalidPage <- discover (port m) Nothing 0
  putStrLn "Storage: competing starts, ordered work, scoped admission, bounded discovery and 32 Begin copies with one callback."

ordering :: Factory -> IO ()
ordering factory = fresh factory $ \m -> do
  Created rid <- write m "one" (StartOrLoad (identify fixture 1))
  let stop = Envelope rid (Message "test" "owner" "stop") (Cancel task) cancelBody
  Right _ <- write m "slot" (Reserve rid task KeepOpen (Duration 1))
  Saved (Accepted (Turn _ _ _ (Just x))) <- write m "claim" (Local rid (Rev 0) (Claim task))
  Right grant <- write m "lease" (Acquire rid x (Worker "Alice") (Duration 4))
  Inserted _ <- write m "stop" (Admit stop)
  saved <- restart m
  Nothing <- get saved (NextPlan rid)
  Right () <- tick saved 1
  Left Ineligible <- write saved "late" (Begin grant)
  Just cancel <- get saved (NextPlan rid)
  Saved (Accepted _) <- write saved "withdrawn" (Publish cancel)
  Image { status = Completed _, slot = Nothing, relay = [] } <- get saved (ByRun rid)
  Created second <- write saved "two" (StartOrLoad (identify fixture 2))
  Right () <- tick saved 10
  Inserted _ <- write saved "tie" (Admit (message second "tie"))
  Just timerPlan@(Plan _ _ _ (Due _ 10) _) <- get saved (NextPlan second)
  Inserted _ <- write saved "more" (Admit (message second "more"))
  Saved (Accepted _) <- write saved "timer" (Publish timerPlan)
  Just good@(Plan r fmt rev trigger _) <- get saved (NextPlan second)
  Aborted Corrupt <- submit (port saved) (req "invalid" (Publish (Plan r fmt rev trigger (Install cancelBody))))
  Saved (Rejected _) <- write saved "rejected" (Publish good)
  Right NotObserved <- observe (port saved) (Outcome (req "invalid" (Publish good)))
  putStrLn "Storage: expired position restored cancellation priority, due timer won the tie, and malformed plans left mail intact."

identities :: Factory -> IO ()
identities factory = fresh factory $ \m -> do
  let original@(Start k fmt input rs) = identify fixture 10
      upgraded = Start k (Format (S.Definition "limits" 2) 6 1) input rs
  Created rid <- write m "one" (StartOrLoad original)
  Owned <- write m "conflict" (StartOrLoad (identify fixture 11))
  Created _ <- write m "free" (StartOrLoad (identify fixture 12))
  b <- restart m
  (pinned,version) <- get b (Locate k)
  check "pinned lookup" (pinned == rid && version == fmt)
  Right DifferentBinding <- observe (port b) (Business upgraded)
  StartConflict <- write b "upgrade" (StartOrLoad upgraded)
  Loaded same <- write b "original" (StartOrLoad original)
  check "duplicate start" (same == rid)
  Replayed Owned <- submit (port b) (req "conflict" (StartOrLoad (identify fixture 11)))
  Aborted Fenced <- submit (port b) (Request auth (Epoch 4) (OpId "fenced") (StartOrLoad original))
  Left Unauthorized <- observe (port b) (Outcome (Request (Authority "other") epoch (OpId "one") (StartOrLoad original)))
  putStrLn "Storage: pinned lookup, atomic overlapping ownership, negative replay and epoch fencing."

operations :: Factory -> IO ()
operations factory = fresh factory $ \m -> do
  Created rid <- write m "open" (StartOrLoad (identify fixture 1))
  ClaimEffect (Rev 0) label <- get m (NextWork rid)
  Right _ <- write m "slot" (Reserve rid label KeepOpen (Duration 1))
  Saved (Accepted (Turn _ _ _ (Just x))) <- write m "claim" (Local rid (Rev 0) (Claim label))
  LeaseAttempt y <- get m (NextWork rid)
  check "wrong lease selection" (x == y)
  let lease = Acquire rid x (Worker "Alice") (Duration 2)
  Right g@(Grant _ r z w e f end) <- write m "lease" lease
  WaitUntil 1 <- get m (NextWork rid)
  Right (Page [] Nothing (Just 1)) <- discover (port m) Nothing 1
  Left Busy <- write m "busy" lease
  let foreignGrant = Grant (Authority "other") r z w e f end
  NoSend (Aborted Unauthorized) <- dispatchOnce (port m) auth epoch (OpId "bad") (OpId "bad/ack")
    foreignGrant (const (fail "foreign grant"))
  let inspect grant rev delivery = do
        check "dispatch binding" (dispatchKey delivery == OperationKey auth rid label &&
          dispatchGrant delivery == grant && dispatchRevision delivery == rev &&
          dispatchAction delivery == putAction fixture () && dispatchCutoff delivery == S.Before 10)
  Sent Unknown (Applied Unconfirmed) <- dispatchOnce (port m) auth epoch (OpId "begin") (OpId "lost") g
    (\info -> inspect g (Rev 2) info >> pure Unknown)
  a <- restart m
  Right () <- tick a 2
  Replayed (Left Busy) <- submit (port a) (req "busy" lease)
  LeaseAttempt _ <- get a (NextWork rid)
  Right newer@(Grant _ _ _ _ _ f2 _) <- write a "takeover" lease
  check "nonmonotone fence" (f2 > f)
  Sent Delivered (Applied RecordedOutcome) <- dispatchOnce (port a) auth epoch (OpId "again") (OpId "ack") newer
    (\info -> inspect newer (Rev 2) info >> pure Delivered)
  LostAuthority <- write a "zombie" (Finish g Delivered)
  CheckReceiver pending <- get a (NextWork rid)
  [Obligation obligation _] <- get a (ReadObligations rid Nothing 1)
  check "wrong obligation" (pending == obligation && obligation == x)
  [] <- get a (ReadObligations rid (Just label) 1)
  [Turn (Rev 1) _ _ _] <- get a (ReadTurns rid (Rev 0) 1)
  [Turn (Rev 2) _ _ _] <- get a (ReadTurns rid (Rev 1) 3)
  Left InvalidPage <- observe (port a) (ReadTurns rid (Rev 0) 0)
  Left InvalidPage <- observe (port a) (ReadObligations rid Nothing 0)
  Saved (Accepted (Turn _ _ _ (Just x2))) <- write a "retry" (Local rid (Rev 2) (Retry x))
  Right final <- write a "last" (Acquire rid x2 w (Duration 2))
  Sent Delivered (Applied RecordedOutcome) <- dispatchOnce (port a) auth epoch (OpId "retry/send") (OpId "retry/ack") final
    (\info -> inspect final (Rev 4) info >> pure Delivered)
  putStrLn "Storage: bounded work, authority-qualified dispatch, takeover, stable retry key and evidence pages."

-- A lost first acknowledgement is especially dangerous for NoRepeat.
-- A receipt is historical even when it contains a successful exposure.
noRepeat :: Factory -> IO ()
noRepeat factory = factory auth epoch [Program single] $ \m -> do
  Created rid <- write m "one" (StartOrLoad (identify single 1))
  Saved (Accepted (Turn _ _ _ (Just x))) <- write m "claim" (Local rid (Rev 0) (Claim task))
  Right g <- write m "grant" (Acquire rid x (Worker "Alice") (Duration 2))
  let send db = dispatchOnce db auth epoch (OpId "begin") (OpId "finish") g
        (const (fail "uncertain or replayed Begin delivered"))
  NoSend (InDoubt _) <- send ((port m) { submit = interrupt m AfterCommit })
  b <- restart m
  NoSend (Replayed (Right _)) <- send (port b)
  WaitUntil 2 <- get b (NextWork rid)
  Right () <- tick b 2
  CheckReceiver y <- get b (NextWork rid)
  check "wrong reconciliation attempt" (x == y)
  Left NeedsReview <- write b "takeover" (Acquire rid x (Worker "Bob") (Duration 2))
  Right NotObserved <- observe (port b) (Outcome (req "finish" (Finish g Delivered)))
  putStrLn "Storage: uncertain NoRepeat Begin suppressed both callbacks and led to reconciliation."
  where
    policy = S.Policy S.MustResolve S.NoRepeat
    single = fixture
      { workflow = (workflow fixture)
          { S.definition = S.Definition "single" 1
          , S.initialise = \_ _ -> Right (S.Await () [S.send task policy ()]) }
      , identify = \i -> let Start k _ body rs = identify fixture i in Start k (formatOf single) body rs }

-- Fixed input, new tail. A revision-only guard misses a changed head.
-- A whole-log version guard needlessly rejects the first publication.
busyHead :: Factory -> IO ()
busyHead factory = fresh factory $ \m -> do
  Created rid <- write m "open" (StartOrLoad (identify fixture 1))
  Saved (Accepted (Turn _ _ _ (Just x))) <- write m "claim" (Local rid (Rev 0) (Claim task))
  Right g <- write m "lease" (Acquire rid x (Worker "Alice") (Duration 4))
  Inserted _ <- write m "head" (Admit (message rid "head"))
  Just plan <- get m (NextPlan rid)
  let tailMail = message rid "tail"
  Inserted pos <- write m "tail" (Admit tailMail)
  Left Ineligible <- write m "too-early" (Begin g)
  Saved (Rejected _) <- write m "publish" (Publish plan)
  Stale <- write m "stale" (Publish plan)
  Pending same <- get m (MessageStatus tailMail)
  check "tail position changed" (same == pos)
  b <- restart m
  Just next <- get b (NextPlan rid)
  Saved (Rejected _) <- write b "consume" (Publish next)
  Right (Exposure actual (Rev 2) _ _) <- write b "start" (Begin g)
  check "live lease was overwritten" (g == actual)
  putStrLn "Storage: intervening tail survived, changed head rejected stale plan, live grant survived restart."

conformance :: Factory -> IO ()
conformance factory = do
  allCuts factory
  competing factory
  ordering factory
  identities factory
  operations factory
  noRepeat factory
  busyHead factory
  workerLaws factory
  recoveryLaws factory

-- Same portable driver on every implementation, including an independently
-- written append-only adapter. No knowledge of SQL, handles or local caches.
workerLaws :: Factory -> IO ()
workerLaws factory = fresh factory $ \d -> do
  ids <- newIORef (0::Int)
  calls <- newIORef (0::Int)
  journal <- newIORef []
  let gen = atomicModifyIORef' ids (\n -> (n+1,OpId ("worker/"++show n)))
      save intent = do
        let bytes = W.savedBytes intent
        check "intent did not roundtrip" (W.readSaved bytes == Right intent)
        check "intent accepted trailing bytes" (W.readSaved (BS.snoc bytes 0) == Left Corrupt)
        modifyIORef' journal (intent:)
      host = W.Host (pure . W.ReceiverCurrent) (port d) auth epoch (Worker "first") (Duration 2) gen save
               (const (pure W.DrainFirst)) id (\_ -> modifyIORef' calls (+1) >> pure Delivered)
      slots = host { W.slotPolicy = const (pure (W.OfferSlot KeepOpen (Duration 1) Nothing)) }
      run h = W.serviceOne h
      push r key = do
        Inserted _ <- write d key (Admit (message r key))
        pure ()
  Created a <- write d "start-a" (StartOrLoad (identify fixture 1))
  push a "seed"
  forM_ [1..32::Int] $ \i -> do
    push a ("busy/"++show i)
    Right (Page [Hint _ [Inbox]] _ _) <- discover (port d) Nothing 2
    W.Published (Saved (Rejected _)) <- run host a
    pure ()
  Image {workflowRev=Rev 0,ready=[(_,_)]} <- get d (ByRun a)
  W.PublishedAtSlot (Slot _ _ (SeqNo 33) 1 KeepOpen) (Saved (Rejected _)) <- run slots a
  push a "behind"
  W.Published (Saved (Accepted _)) <- run slots a
  W.NoCapacity <- run (host {W.withCapacity = const (pure W.NoCapacity)}) a
  LeaseAttempt (Attempt label _) <- get d (NextWork a)
  let expected = OperationKey auth a label
      wrong = W.ReceiverCurrent (OperationKey auth (Run 9999) label)
  beforeHold <- readIORef ids
  forM_ [W.ReceiverUnverified,W.ReceiverLost,wrong] $ \evidence -> do
    let blocked = host { W.continuity = const (pure evidence) }
    W.ReceiverHeld key <- run blocked a
    check "wrong hold" (key==expected)
    Nothing <- W.withReceiver blocked expected (fail "issued negative proof" :: IO ())
    pure ()
  afterHold <- readIORef ids
  check "blocked worker allocated requests" (beforeHold==afterHold)
  0 <- readIORef calls
  W.Dispatched _ Delivered RecordedOutcome <- run host a
  Process (Mail _ _) <- get d (NextWork a)
  1 <- readIORef calls
  Created b <- write d "start-b" (StartOrLoad (identify fixture 2))
  Right _ <- write d "pause" (Reserve b task PauseFresh (Duration 2))
  let later = message b "deferred"
  Deferred <- write d "first" (Admit later)
  Right () <- tick d 2
  Replayed Deferred <- submit (port d) (req "first" (Admit later))
  Right NotObserved <- observe (port d) (MessageStatus later)
  Inserted (Position 2 _) <- write d "retry" (Admit later)
  -- An empty page with a continuation is not the end of the sweep.
  let cursor = Cursor (frame "test-cursor" ())
      scan Nothing _ = pure (Right (Page [] (Just cursor) (Just 4)))
      scan (Just c) _ | c == cursor = pure (Right (Page [Hint a [],Hint a [],Hint b []] Nothing Nothing))
      scan _ _ = fail "invalid continuation"
      one = W.Budget 1 5000000
  Right pump <- W.newPump (host { W.port=(port d){discover=scan} }) 3
  W.Slice [] _ False Nothing <- W.runSlice pump (W.Budget 0 1)
  W.Slice [] (Just 4) False Nothing <- W.runSlice pump one
  W.Slice [(r1,W.Published _)] _ False Nothing <- W.runSlice pump one
  W.Slice [(r2,W.Published _)] _ True Nothing <- W.runSlice pump one
  check "starvation or lost continuation" (r1==a && r2==b)
  W.Slice [] (Just 4) False Nothing <- W.runSlice pump one
  -- Losing Begin cannot call the receiver. Losing Finish must retain the
  -- actual acknowledgement, so resolution never needs a second callback.
  let cutting :: Bool -> Storage IO
      cutting beginCut = (port d) { submit = \r@(Request _ _ _ cmd) -> case cmd of
        Begin _ | beginCut -> interrupt d AfterCommit r
        Finish _ _ | not beginCut -> interrupt d AfterCommit r
        _ -> submit (port d) r }
  W.Published (Saved (Accepted _)) <- run host b
  W.Resolve beginIntent <- run (host {W.port=cutting True}) b
  1 <- readIORef calls
  W.withRequest beginIntent $ \r -> do
    Right (Found _) <- observe (port d) (Outcome r)
    pure ()
  Created c <- write d "start-c" (StartOrLoad (identify fixture 3))
  W.Published (Saved (Accepted _)) <- run host c
  W.Resolve finishIntent <- run (host {W.port=cutting False}) c
  2 <- readIORef calls
  logged <- readIORef journal
  check "write without intent" (all (`elem` logged) [beginIntent,finishIntent])
  restored <- restart d
  Right (Found (W.PriorBegin (Right _))) <- W.resolve (port restored) beginIntent
  Right (Found (W.PriorFinish RecordedOutcome)) <- W.resolve (port restored) finishIntent
  forM_ [beginIntent,finishIntent] $ \intent -> W.withRequest intent $ \r -> do
    Right (Found _) <- observe (port restored) (Outcome r)
    Replayed _ <- submit (port restored) r
    pure ()
  2 <- readIORef calls
  -- Loss between the first check and the guarded send must preserve
  -- exposure. The receiver never supplied an acknowledgement.
  Created late <- write restored "start-late" (StartOrLoad (identify fixture 4))
  samples <- newIORef (0::Int)
  let changed key = atomicModifyIORef' samples $ \n ->
        (n+1,if n==0 then W.ReceiverCurrent key else W.ReceiverLost)
      cautious = host { W.port=port restored, W.continuity=changed }
  W.Published (Saved (Accepted _)) <- run cautious late
  W.ReceiverHeld (OperationKey _ heldRun _) <- run cautious late
  check "late loss wrong run" (heldRun==late)
  2 <- readIORef samples
  2 <- readIORef calls
  (pending:_) <- readIORef journal
  Right (Found (W.PriorBegin (Right _))) <- W.resolve (port restored) pending
  W.SleepUntil 4 <- run cautious late
  Right () <- tick restored 4
  W.ReceiverHeld _ <- run cautious late
  3 <- readIORef samples
  2 <- readIORef calls
  putStrLn "Receiver holds before acquisition and after Begin preserved exposure without a callback."
  putStrLn "Worker passed busy inbox, cut, capacity, grant continuation, deferred admission, cursor wrap and lost Begin/Finish."


-- A new grant does not undo an earlier Begin. Losing that grant before
-- Begin must not strand the run or invent exposure for a first lease.
recoveryLaws :: Factory -> IO ()
recoveryLaws factory = fresh factory $ \d -> do
  let start n = do
        Created r <- write d ("start"++show n) (StartOrLoad (identify fixture n))
        Saved (Accepted (Turn _ _ _ (Just x))) <- write d ("claim"++show n) (Local r (Rev 0) (Claim task))
        pure (r,x)
      lease r x = Acquire r x (Worker "B") (Duration 2)
  (r,x) <- start 1
  (u,y) <- start 2
  Right g <- write d "grant" (lease r x)
  Sent Unknown (Applied Unconfirmed) <- dispatchOnce (port d) auth epoch (OpId "begin") (OpId "finish") g (const (pure Unknown))
  (early,e) <- start 3
  (replyRun,yet) <- start 4
  let expose key rid x' = do
        Right grant <- write d key (lease rid x')
        Sent Unknown (Applied Unconfirmed) <- dispatchOnce (port d) auth epoch (OpId (key++"/begin")) (OpId (key++"/end")) grant (const (pure Unknown))
        pure ()
  expose "early" early e
  expose "reply" replyRun yet
  Right () <- tick d 3
  Right _ <- write d "early-replacement" (lease early e)
  Right _ <- write d "retry-cut" (ReserveDispatch replyRun task PauseFresh (Duration 5))
  Right held <- write d "held" (lease replyRun yet)
  Inserted _ <- write d "reply-admit" (Admit (Envelope replyRun (Message "test" "receiver" "early") (Reply task) (putEvent fixture True)))
  Left Ineligible <- write d "blocked" (Begin held)
  Just earlier <- get d (NextPlan replyRun)
  Saved (Accepted _) <- write d "settle" (Publish earlier)
  RunComplete <- get d (NextWork replyRun)
  Right () <- tick d 9
  Left NoSuchWork <- write d "negative" (Reserve r task PauseFresh (Duration 8))
  Right (Slot _ _ _ 10 _) <- write d "cut" (ReserveDispatch r task PauseFresh (Duration 8))
  Right _ <- write d "replacement" (lease r x)
  Right _ <- write d "first" (lease u y)
  Nothing <- get d (NextCheck r Nothing)
  b <- restart d
  Right () <- tick b 12
  Replayed (Left NoSuchWork) <- submit (port b) (req "negative" (Reserve r task PauseFresh (Duration 8)))
  Replayed (Right (Slot _ _ _ 10 _)) <- submit (port b) (req "cut" (ReserveDispatch r task PauseFresh (Duration 8)))
  CheckReceiver earlyCheck <- get b (NextWork early)
  check "first poll beyond both expiry and cutoff" (earlyCheck==e)
  Nothing <- get b (NextCheck u Nothing)
  Process (Due _ 10) <- get b (NextWork u)
  Left Ineligible <- write b "expired" (lease r x)
  CheckReceiver z <- get b (NextWork r)
  Just a <- get b (NextCheck r Nothing)
  Right (Page hs Nothing _) <- discover (port b) Nothing 8
  check "lost or invented exposure" (x==z && x==a && Hint r [Reconcile] `elem` hs && Hint u [Timer] `elem` hs)
  let readOnly = (port b) {submit = \_ -> fail "reconciler attempted write"}
      budget = W.Budget 8 5000000
  Right pump <- W.newReconciler readOnly 8 60000000
  W.Slice [(r1,W.Investigate p),(r3,W.Investigate p3)] _ True Nothing <- W.runSlice pump budget
  W.Slice [(r2,W.CoolingDown q wait),(_,W.CoolingDown _ _)] _ True Nothing <- W.runSlice pump budget
  check "incorrect recovery or backoff" (r1==r && r2==r && r3==early && p3==e && p==x && q==x && wait>0)
  Right () <- tick b 999
  Just _ <- get b (NextCheck r Nothing)
  let proof = Envelope r (Message "test" "receiver" "proof") (Reply task) (putEvent fixture True)
  Inserted _ <- write b "admit" (Admit proof)
  Just plan <- get b (NextPlan r)
  Saved (Accepted _) <- write b "publish" (Publish plan)
  RunComplete <- get b (NextWork r)
  Nothing <- get b (NextCheck r Nothing)
  putStrLn "Recovery passed abandoned replacement vs first grant, deadline, restart, backoff and late proof."
