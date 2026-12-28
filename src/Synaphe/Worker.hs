{-# LANGUAGE RankNTypes, GADTs #-}
-- | Trusted, database-independent driver. No background threads, membership
-- service or author-visible transport. Callers own supervision and storage.
module Synaphe.Worker
  ( Host(..), Continuity(..), withReceiver, Progress(..), SlotPolicy(..), serviceOne, retained
  , Historical(..), resolve, SavedRequest, saveRequest, savedBytes, readSaved, withRequest
  , Pump, newPump, newReconciler, pollAgain, Budget(..), Slice(..), runSlice
  ) where

import Control.Concurrent.MVar
import Control.Exception (Exception,catch,throwIO)
import Data.List (nub)
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Data.IORef
import Data.Word (Word64)
import GHC.Clock (getMonotonicTimeNSec)
import Numeric.Natural (Natural)
import Synaphe (Time,Label)
import Synaphe.Storage
import Synaphe.Storage.Backend (SavedRequest,saveRequest,savedBytes,readSaved,withRequest)

-- The host may rotate the preferred label via the optional cursor.
data SlotPolicy = DrainFirst | OfferSlot Intake Duration (Maybe Label)
  deriving (Eq,Show)

-- Host evidence is scoped to the stable operation, never an attempt ID.
-- Obtain it from an independent custodian or authoritative reconciliation.
data Continuity = ReceiverCurrent OperationKey | ReceiverUnverified | ReceiverLost
  deriving (Eq,Show)

data Host = Host
  { continuity :: OperationKey -> IO Continuity
  , port :: Storage IO, authority :: Authority, epoch :: Epoch
  , worker :: Worker, lease :: Duration
  , freshId :: IO OpId
  , retain :: SavedRequest -> IO ()
  , slotPolicy :: Run -> IO SlotPolicy
  , withCapacity :: IO Progress -> IO Progress
  , deliver :: DispatchInfo -> IO Transport }

-- Use this for proof issuance/refusal as well as dispatch. The receiver
-- must independently fence stale instances and check custody atomically
-- with the actual mutation. This host observation cannot lock a remote DB.
withReceiver :: Host -> OperationKey -> IO a -> IO (Maybe a)
withReceiver h key@(OperationKey owner _ _) action
  | owner /= authority h = pure Nothing
  | otherwise = do
      evidence <- continuity h key
      if evidence == ReceiverCurrent key then Just <$> action else pure Nothing

-- Only the fresh Begin continuation can encounter this local interruption.
-- Do not invent a Finish or issue a second call when evidence disappears.
data Hold = Hold deriving Show
instance Exception Hold

-- Call retain before entering the adapter, including for Begin and Finish.
-- On cancellation the saved request may still need Outcome reconciliation.
retained :: Host -> Storage IO
retained h = base { submit = \r -> retain h (saveRequest r) >> submit base r }
  where base = port h

data Progress
  = Published Publication
  | PublishedAtSlot Slot Publication
  | Dispatched Attempt Transport Finish
  | FinishAborted Attempt Transport SavedRequest Failure
  | Denied Denial
  | Revisit
  | SleepUntil Time
  | Investigate Attempt
  | ReceiverHeld OperationKey
  | CoolingDown Attempt Word64
  | Resolve SavedRequest
  | Conflict
  | Suspended Failure
  | NoCapacity
  | Idle | Complete | NeedsInspection
  deriving Eq

-- Recovered evidence cannot be passed to a receiver. Even a confirmed
-- Begin reports only the attempt that may have escaped.
data Historical
  = PriorStart StartResult | PriorAdmission Admission | PriorTurn Publication
  | PriorReservation (Either Denial Slot) | PriorLease (Either Denial Grant)
  | PriorBegin (Either Denial Attempt) | PriorFinish Finish
  deriving (Eq,Show)

resolve :: Storage IO -> SavedRequest -> IO (Observation Historical)
resolve store saved = withRequest saved $ \req@(Request _ _ _ cmd) -> do
  answer <- observe store (Outcome req)
  pure $ case answer of
    Left err -> Left err
    Right NotObserved -> Right NotObserved
    Right DifferentBinding -> Right DifferentBinding
    Right Retired -> Right Retired
    Right (Found value) -> Right (Found (historical cmd value))
  where
    historical :: Command a -> a -> Historical
    historical (StartOrLoad _) = PriorStart
    historical (Admit _) = PriorAdmission
    historical (Publish _) = PriorTurn
    historical (Local _ _ _) = PriorTurn
    historical (ReserveDispatch _ _ _ _) = PriorReservation
    historical (Reserve _ _ _ _) = PriorReservation
    historical (Acquire _ _ _ _) = PriorLease
    historical (Begin _) = PriorBegin . fmap exposed
    historical (Finish _ _) = PriorFinish
    exposed (Exposure (Grant _ _ x _ _ _ _) _ _ _) = x

-- One plan (optionally preceded by a reservation), claim, or Acquire -> Begin -> callback -> Finish.
-- The latter is a single scheduling continuation, with separate transactions.
serviceOne :: Host -> Run -> IO Progress
serviceOne h rid = readPoint (NextWork rid) drive
  where
    store = retained h
    readPoint :: Query a -> (a -> IO Progress) -> IO Progress
    readPoint q use = observe store q >>= \answer -> case answer of
      Right (Found value) -> use value
      Right NotObserved -> pure (Suspended MissingRun)
      Right _ -> pure Conflict
      Left err -> pure (Suspended err)
    issue :: Command a -> (a -> IO Progress) -> IO Progress
    issue command use = do
      key <- freshId h
      let req = Request (authority h) (epoch h) key command
      submit store req >>= \answer -> case answer of
        Applied v -> use v
        -- A stale host counter or a duplicated submission cannot create a
        -- new grant continuation. Recover the exact prior outcome instead.
        Replayed _ -> pure (Resolve (saveRequest req))
        BindingConflict -> pure Conflict
        Aborted e -> pure (Suspended e)
        InDoubt r -> pure (Resolve (saveRequest r))
    publish = readPoint (NextPlan rid) $ \plan -> case plan of
      Just p -> issue (Publish p) (pure . Published)
      Nothing -> pure Revisit
    drive (Process Mail{}) = slotPolicy h rid >>= \policy -> case policy of
      DrainFirst -> publish
      OfferSlot intake size after -> readPoint (Reservable rid after) $ \candidate ->
        case candidate of
          Nothing -> publish
          Just k -> issue (ReserveDispatch rid k intake size) $ \answer -> case answer of
            Left why -> pure (Denied why)
            Right cut -> do
              -- Even if the slot expires between visits, a busy run still
              -- gets a publication attempt. Re-read the current winner.
              progress <- publish
              pure $ case progress of
                Published p -> PublishedAtSlot cut p
                other -> other
    drive (Process Due{}) = publish
    drive (ClaimEffect rev label) = issue (Local rid rev (Claim label)) (pure . Published)
    drive (LeaseAttempt x@(Attempt label _)) = withCapacity h $ do
      let key = OperationKey (authority h) rid label
          guardedSend info
            | dispatchKey info /= key = throwIO Hold
            | otherwise = withReceiver h key (deliver h info) >>= maybe (throwIO Hold) pure
      answer <- withReceiver h key (dispatch x guardedSend) `catch` (\Hold -> pure Nothing)
      pure (maybe (ReceiverHeld key) id answer)
    drive (WaitUntil t) = pure (SleepUntil t)
    drive (CheckReceiver x) = pure (Investigate x)
    drive NoWork = pure Idle
    drive RunComplete = pure Complete
    drive InspectFault = pure NeedsInspection
    dispatch x guardedSend =
      issue (Acquire rid x (worker h) (lease h)) $ \grant -> case grant of
        Left why -> pure (Denied why)
        Right g@(Grant a r actual w e _ _)
          | (a,r,actual,w,e) == (authority h,rid,x,worker h,epoch h) -> do
              b <- freshId h
              f <- freshId h
              if b == f then pure Conflict else do
                result <- dispatchOnce store a e b f g guardedSend
                pure $ case result of
                  Sent ack (Applied value) -> Dispatched x ack value
                  Sent _ (InDoubt req) -> Resolve (saveRequest req)
                  Sent ack (Replayed _) -> Resolve (saveRequest (Request a e f (Finish g ack)))
                  Sent _ BindingConflict -> Conflict
                  Sent ack (Aborted err) -> FinishAborted x ack (saveRequest (Request a e f (Finish g ack))) err
                  NoSend (Applied (Left why)) -> Denied why
                  NoSend (Applied (Right _)) -> Suspended Corrupt
                  NoSend (Replayed _) -> Resolve (saveRequest (Request a e b (Begin g)))
                  NoSend (InDoubt req) -> Resolve (saveRequest req)
                  NoSend BindingConflict -> Conflict
                  NoSend (Aborted err) -> Suspended err
          | otherwise -> pure (Suspended Corrupt)

-- Two independent cursors. The evidence pump cannot submit any command.
-- Rotation and per-attempt backoff are disposable hints, never permissions.
data Mode = Drive Host | Inspect Word64
data Queue = Queue (Maybe Cursor) [Run] (Maybe Time)
type Rotation = (Map.Map Run Label, Map.Map (Run,Label) (Natural,Word64), Set.Set Run)

-- Retire runs absent for a full sweep. Expired cooldowns need no history.
beginSweep :: IORef Rotation -> Word64 -> IO ()
beginSweep ref delay = do
  now <- (`div` 1000) <$> getMonotonicTimeNSec
  atomicModifyIORef' ref $ \(labels,times,seen) ->
    let keep (r,_) (_,at) = Set.member r seen && now-at < delay
    in ((Map.restrictKeys labels seen,Map.filterWithKey keep times,Set.empty),())
data Pump = Pump (Storage IO) Mode Natural (MVar Queue) (IORef Rotation)
data Budget = Budget { visits :: Int, micros :: Word64 } deriving (Eq,Show)
data Slice = Slice { results :: [(Run,Progress)], nextWake :: Maybe Time
                   , sweepComplete :: Bool, scanFailure :: Maybe Failure } deriving Eq

newPump :: Host -> Natural -> IO (Either Failure Pump)
newPump h = makePump (port h) (Drive h)

-- Delay is in host monotonic microseconds. The caller schedules checks
-- independently of receiver capacity, including while normal mail wins.
newReconciler :: Storage IO -> Natural -> Word64 -> IO (Either Failure Pump)
newReconciler store n delay = makePump store (Inspect delay) n

makePump :: Storage IO -> Mode -> Natural -> IO (Either Failure Pump)
makePump _ _ 0 = pure (Left InvalidPage)
makePump store mode n = do
  q <- newMVar (Queue Nothing [] Nothing)
  Right . Pump store mode (min 1024 n) q <$> newIORef (Map.empty,Map.empty,Set.empty)

-- Never infer sleep permission from a completed pre-service traversal.
pollAgain :: Slice -> Bool
pollAgain s = not (sweepComplete s) || any (changed . snd) (results s)
  where
    changed Published{} = True
    changed PublishedAtSlot{} = True
    changed Dispatched{} = True
    changed FinishAborted{} = True
    changed Resolve{} = True
    changed Revisit = True
    changed _ = False

checkOne :: Storage IO -> IORef Rotation -> Word64 -> Run -> IO Progress
checkOne store rotation delay r = do
  after <- (\(labels,_,_) -> Map.lookup r labels) <$> readIORef rotation
  observe store (NextCheck r after) >>= \answer -> case answer of
    Right (Found (Just x@(Attempt k n))) -> do
      now <- (`div` 1000) <$> getMonotonicTimeNSec
      atomicModifyIORef' rotation $ \(labels,times,seen) ->
        let advanced = Map.insert r k labels
            key = (r,k)
        in case Map.lookup key times of
          Just (old,at) | n == old && now-at < delay ->
            ((advanced,times,Set.insert r seen),CoolingDown x (delay-(now-at)))
          _ -> ((advanced,if delay==0 then times else Map.insert key (n,now) times,Set.insert r seen),Investigate x)
    Right (Found Nothing) -> pure Idle
    Right NotObserved -> pure (Suspended MissingRun)
    Left e -> pure (Suspended e)
    Right _ -> pure Conflict

-- At most one traversal page. A post-write peek refreshes the global wake
-- without consuming or replacing the ongoing sweep. No lock spans a visit.
runSlice :: Pump -> Budget -> IO Slice
runSlice (Pump store mode size lock rotation) (Budget count limit) = do
  start <- getMonotonicTimeNSec
  let visit r = case mode of
        Inspect delay -> checkOne store rotation delay r
        Drive h -> serviceOne h r >>= \result -> case result of
          Investigate _ -> checkOne store rotation 0 r
          _ -> pure result
      accepts reasons = case mode of
        Inspect _ -> Reconcile `elem` reasons
        Drive _ -> True
      refresh s = case mode of
        Drive _ | not (null (results s)), scanFailure s == Nothing ->
          discover store Nothing 1 >>= \fresh -> pure $ case fresh of
            Left e -> s { nextWake = Nothing, scanFailure = Just e }
            Right (Page _ _ wake) -> s { nextWake = wake }
        _ -> pure s
      loop left canScan acc = do
        now <- getMonotonicTimeNSec
        let expired = left <= 0 || (now-start) `div` 1000 >= limit
        selected <- modifyMVar lock $ \q@(Queue cursor waiting wake) ->
          if expired then pure (q,Left (Slice (reverse acc) wake (null waiting && cursor==Nothing && not canScan) Nothing))
          else case waiting of
            r:rest -> pure (Queue cursor rest wake,Right r)
            [] | not canScan -> pure (q,Left (Slice (reverse acc) wake (cursor==Nothing) Nothing))
               | otherwise -> do
                  page <- discover store cursor size
                  case page of
                    Left err -> pure (q,Left (Slice (reverse acc) Nothing False (Just err)))
                    Right (Page hints next future) -> do
                      case cursor of
                        Nothing -> beginSweep rotation (case mode of Inspect d -> d; Drive _ -> 0)
                        Just _ -> pure ()
                      case nub [r | Hint r rs <- hints, accepts rs] of
                        [] -> pure (Queue next [] future,Left (Slice (reverse acc) future (next==Nothing) Nothing))
                        r:rest -> pure (Queue next rest future,Right r)
        case selected of
          Left report -> refresh report
          Right r -> do
            result <- visit r
            loop (left-1) False ((r,result):acc)
  loop count True []
