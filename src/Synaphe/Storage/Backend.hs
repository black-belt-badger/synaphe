{-# LANGUAGE GADTs, RankNTypes, ScopedTypeVariables, DeriveGeneric, DeriveAnyClass #-}
-- | Supported driver interface. Execute 'decide' and install its batch under
-- one protected transaction. Its result is never a commit acknowledgement.
module Synaphe.Storage.Backend
  ( Backend(..), Access(..), Scope(..), Prepared, prepare, scopes, operationId
  , Verdict(..), decide, Batch, answer, record, changedRun
  , StoredRun, RunHead(..), runHead, imageOf, messageOf, newestMessage, restoreRun, extendRun, workSchedule, legacySchedule
  , SavedRequest, saveRequest, savedBytes, readSaved, withRequest
  , Record, acquiredGrant, begunGrant, recordId, recordTime, recordHead, encodeRecord, decodeRecord, replay, replayWithSeen
  , ShadowCodec(..), freezeShadow, freezeChecked, compareShadow, compareShadowAt, compareSuffix
  , ShadowFold, startShadow, pushShadow, shadowProjections, finishShadow, checkTyped
  , query, work, hints, wakes, scan
  ) where

import Control.Monad (unless,foldM)
import Data.Binary (Binary, encode, decodeOrFail)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as B
import Data.List (sortOn)
import Data.Maybe (isJust)
import qualified Data.Set as Set
import qualified Data.Map.Strict as Map
import GHC.Generics (Generic)
import Numeric.Natural (Natural)
import Synaphe (Time, Label)
import Synaphe.Storage
import Synaphe.Storage.Kernel
import Synaphe.Storage.Snapshot (ShadowCodec(..),freeze,rebuild,agreeAt,typedCheck)
import Synaphe.Storage.Program

data Backend = Backend Authority Epoch [Program]

-- | These reads must be authoritative. Raise a driver error on failure.
-- Nothing means proven absence at this snapshot. In decide the driver must
-- also protect absence and hold the epoch through installation and commit.
data Access m = Access
  { operationAt :: OpId -> m (Maybe Record)
  , startAt :: StartKey -> m (Maybe (Run,Start))
  , resourceTaken :: Resource -> m Bool
  , messageAt :: Message -> m (Maybe (Envelope,MailState))
  , runAt :: Run -> m (Maybe StoredRun)
  , allocate :: m Run
  , gateTime :: m Time
  }

-- The operation and epoch are always guarded. Scope identifies additional
-- predicates, including the absence of an admission or resource ownership.
data Scope = Starting StartKey [Resource] | Admitting Message Run | OnRun Run
  deriving (Eq,Show)

-- RunHead counts every installed run record, even those with no accepted turn.
data RunHead = RunHead Run Natural deriving (Eq,Show,Generic,Binary)
data StoredRun = StoredRun Authority Epoch RunHead Machine !(Set.Set String)

runHead :: StoredRun -> RunHead
runHead (StoredRun _ _ h _ _) = h
imageOf :: StoredRun -> Image
imageOf (StoredRun _ _ _ m _) = image m

messageOf :: Message -> StoredRun -> Maybe (Envelope,MailState)
messageOf key (StoredRun _ _ _ m _) = lookupMessage key m

newestMessage :: StoredRun -> Maybe (Envelope,MailState)
newestMessage (StoredRun _ _ _ m _) = latestMessage m

-- Closed data representation of a typed request. Outcome decoding is selected
-- by the original command, never by an unchecked caller-provided type.
data Op = OStart Start | OAdmit Envelope | OPublish Plan | OLocal Run Rev Control
        | OReserve Run Label Intake Duration | OAcquire Run Attempt Worker Duration
        | OBegin Grant | OFinish Grant Transport | ODispatchSlot Run Label Intake Duration deriving (Eq,Generic,Binary)
data Fact = Initial Frame | Advanced Turn | NoTurn deriving (Eq,Generic,Binary)
data Record = Record Authority Epoch Time OpId Op Frame Fact (Maybe RunHead)
  deriving (Eq,Generic,Binary)

-- Recovery metadata only. Read this on verified receipts, never as
-- authority to continue a dispatch.
acquiredGrant :: Record -> Either Failure (Maybe Grant)
acquiredGrant (Record _ _ _ _ OAcquire{} bytes _ _) = do
  resultOfLease <- unframe "receipt" bytes :: Either Failure (Either Denial Grant)
  pure (either (const Nothing) Just resultOfLease)
acquiredGrant _ = Right Nothing

-- | The grant of a successful historical Begin. A denial never counts as
-- a send, and this observation grants no permission to invoke a receiver.
begunGrant :: Record -> Either Failure (Maybe Grant)
begunGrant (Record _ _ _ _ (OBegin grant) bytes _ _) = do
  outcome <- unframe "receipt" bytes :: Either Failure (Either Denial Exposure)
  pure (either (const Nothing) (const (Just grant)) outcome)
begunGrant _ = Right Nothing

recordId :: Record -> OpId
recordId (Record _ _ _ k _ _ _ _) = k
recordTime :: Record -> Time
recordTime (Record _ _ t _ _ _ _ _) = t
recordHead :: Record -> Maybe RunHead
recordHead (Record _ _ _ _ _ _ _ h) = h

encodeRecord :: Record -> BS.ByteString
encodeRecord row = B.toStrict (encode ("synaphe-record" :: String, 1 :: Natural, row))

decodeRecord :: BS.ByteString -> Either Failure Record
decodeRecord bytes = case decodeOrFail (B.fromStrict bytes) of
  Right (rest,_,(tag,v,row))
    | tag /= ("synaphe-record" :: String) || v /= (1 :: Natural) -> Left Incompatible
    | B.null rest && encodeRecord row == bytes -> Right row
  _ -> Left Corrupt

packet :: Binary a => Op -> (Op,Frame -> Either Failure a)
packet op = (op,unframe "receipt")

wire :: Command a -> (Op,Frame -> Either Failure a)
wire command = case command of
  StartOrLoad x -> packet (OStart x)
  Admit x -> packet (OAdmit x)
  Publish x -> packet (OPublish x)
  Local r n x -> packet (OLocal r n x)
  ReserveDispatch r k p d -> packet (ODispatchSlot r k p d)
  Reserve r k p d -> packet (OReserve r k p d)
  Acquire r x w d -> packet (OAcquire r x w d)
  Begin g -> packet (OBegin g)
  Finish g ack -> packet (OFinish g ack)

-- Trusted host intent journal. Reuse the closed command vocabulary, but
-- namespace it separately from committed receipts and dispatch permissions.
data SavedRequest = Intent Authority Epoch OpId Op deriving Eq

saveRequest :: Request a -> SavedRequest
saveRequest (Request a e k cmd) = Intent a e k (fst (wire cmd))

savedBytes :: SavedRequest -> BS.ByteString
savedBytes (Intent a e k cmd) =
  B.toStrict (encode ("synaphe-intent" :: String, 1 :: Natural, a,e,k,cmd))

readSaved :: BS.ByteString -> Either Failure SavedRequest
readSaved bytes = case decodeOrFail (B.fromStrict bytes) of
  Right (rest,_,(tag,v,a,e,k,cmd))
    | tag /= ("synaphe-intent" :: String) || v /= (1 :: Natural) -> Left Incompatible
    | B.null rest && savedBytes item == bytes -> validateOwner a cmd >> Right item
    where item = Intent a e k cmd
  _ -> Left Corrupt

withRequest :: forall b. SavedRequest -> (forall x. Request x -> b) -> b
withRequest (Intent a e k op) use = case op of
  OStart s -> send (StartOrLoad s)
  OAdmit msg -> send (Admit msg)
  OPublish p -> send (Publish p)
  OLocal r rev c -> send (Local r rev c)
  ODispatchSlot r label p d -> send (ReserveDispatch r label p d)
  OReserve r label policy duration -> send (Reserve r label policy duration)
  OAcquire r x w duration -> send (Acquire r x w duration)
  OBegin g -> send (Begin g)
  OFinish g result' -> send (Finish g result')
  where
    send :: Command x -> b
    send cmd = use (Request a e k cmd)

result :: Binary a => a -> Frame
result = frame "receipt"

data Prepared a = Prepared Backend OpId Op (Frame -> Either Failure a)
data Verdict a = Duplicate a | Conflict | CommitNeeded (Batch a)
data Batch a = Batch a Record (Maybe StoredRun)

answer :: Batch a -> a
answer (Batch value _ _) = value
record :: Batch a -> Record
record (Batch _ row _) = row
changedRun :: Batch a -> Maybe StoredRun
changedRun (Batch _ _ change) = change

prepare :: Backend -> Request a -> Either Failure (Prepared a)
prepare backend@(Backend owner era _) (Request a e key cmd)
  | a /= owner = Left Unauthorized
  | e /= era = Left Fenced
  | otherwise = do
      let (op,decode) = wire cmd
      validateOwner owner op
      B.length (encode (key,op)) `seq` Right (Prepared backend key op decode)

validateOwner :: Authority -> Op -> Either Failure ()
validateOwner owner op = case op of
  OBegin g -> check g
  OFinish g _ -> check g
  _ -> Right ()
  where check (Grant a _ _ _ _ _ _) = unless (a == owner) (Left Unauthorized)

operationId :: Prepared a -> OpId
operationId (Prepared _ key _ _) = key
scopes :: Prepared a -> Scope
scopes (Prepared _ _ op _) = scope op

scope :: Op -> Scope
scope op = case op of
  OStart (Start key _ _ rs) -> Starting key (sortOn encode rs)
  OAdmit (Envelope rid key _ _) -> Admitting key rid
  OPublish (Plan rid _ _ _ _) -> OnRun rid
  OLocal rid _ _ -> OnRun rid
  ODispatchSlot rid _ _ _ -> OnRun rid
  OReserve rid _ _ _ -> OnRun rid
  OAcquire rid _ _ _ -> OnRun rid
  OBegin (Grant _ rid _ _ _ _ _) -> OnRun rid
  OFinish (Grant _ rid _ _ _ _ _) _ -> OnRun rid

-- Resolve exact retries before looking up current eligibility or sampling time.
evidence :: Prepared a -> Record -> Observation a
evidence (Prepared (Backend a e _) key op decode) (Record owner era _ k old bytes _ _)
  | (owner,era,k) /= (a,e,key) = Left Corrupt
  | old /= op = Right DifferentBinding
  | otherwise = Found <$> decode bytes

-- Read only this operation's conflict domains. A driver may take its locks
-- ahead of time from scopes, or acquire them incrementally in this order.
data Facts = KnownStart Run Start | Occupied | NewRun Run
           | KnownMessage Envelope MailState | Current (Maybe StoredRun)

facts :: Monad m => Access m -> Scope -> m Facts
facts db s = case s of
  Starting key rs -> startAt db key >>= maybe (owners rs) (pure . uncurry KnownStart)
  Admitting key rid -> messageAt db key >>= maybe (current rid) (pure . uncurry KnownMessage)
  OnRun rid -> current rid
  where
    current rid = Current <$> runAt db rid
    owners [] = NewRun <$> allocate db
    owners (r:rs) = do
      taken <- resourceTaken db r
      if taken then pure Occupied else owners rs

decide :: Monad m => Access m -> Prepared a -> m (Either Failure (Verdict a))
decide db p@(Prepared backend key op decode) = do
  prior <- operationAt db key
  case prior of
    Just old -> pure $ do
      receipt <- evidence p old
      case receipt of
        Found value -> Right (Duplicate value)
        DifferentBinding -> Right Conflict
        _ -> Left Corrupt
    Nothing -> do
      inputs <- facts db (scope op)
      t <- gateTime db
      pure $ do
        (row@(Record _ _ _ _ _ bytes _ _),change) <- reduce backend key op inputs t
        value <- decode bytes
        -- Force the canonical payload before the driver can install anything.
        BS.length (encodeRecord row) `seq` Right (CommitNeeded (Batch value row change))

reduce :: Backend -> OpId -> Op -> Facts -> Time -> Either Failure (Record,Maybe StoredRun)
reduce (Backend a e ps) key@(OpId identifier) op inputs t = case (op,inputs) of
  (OStart start,KnownStart rid old) -> do
    unless (baseKey old == baseKey start) (Left Corrupt)
    unchanged (if old == start then Loaded rid else StartConflict)
  (OStart _,Occupied) -> unchanged Owned
  (OStart _,NewRun (Run 0)) -> Left Corrupt
  (OStart start,NewRun rid) -> do
    opened <- openRun a ps rid t start
    case opened of
      Left err -> unchanged (InvalidStart err)
      Right m -> done (Created rid) (Initial (initial (image m))) (Just (StoredRun a e (RunHead rid 1) m (Set.singleton identifier)))
  (OAdmit env@(Envelope _ k _ _),KnownMessage old@(Envelope _ other _ _) state) -> do
    unless (k == other) (Left Corrupt)
    unchanged (if old == env then Existing state else KeyConflict)
  (OAdmit env@(Envelope rid _ _ _),_) -> change rid (admit env)
  (OPublish p@(Plan rid _ _ _ _),_) -> change rid (publish p)
  (OLocal rid rev c,_) -> change rid (local rev c)
  (OReserve rid k intake size,_) -> change rid (Right . reserve False key k intake size)
  (ODispatchSlot rid k intake size,_) -> change rid (Right . reserve True key k intake size)
  (OAcquire rid x worker size,_) -> change rid (Right . acquire a e x worker size)
  (OBegin g@(Grant _ rid _ _ _ _ _),_) -> change rid (begin e g)
  (OFinish g@(Grant _ rid _ _ _ _ _) ack,_) -> change rid (Right . finish g ack)
  _ -> Left Corrupt
  where
    done :: Binary b => b -> Fact -> Maybe StoredRun -> Either Failure (Record,Maybe StoredRun)
    done value witnessFact update =
      Right (Record a e t key op (result value) witnessFact (runHead <$> update),update)
    unchanged :: Binary b => b -> Either Failure (Record,Maybe StoredRun)
    unchanged value = done value NoTurn Nothing
    change :: Binary b => Run -> (Machine -> Either Failure (Machine,b))
           -> Either Failure (Record,Maybe StoredRun)
    change rid f = case inputs of
      Current Nothing -> Left MissingRun
      Current (Just stored@(StoredRun _ _ (RunHead _ n) _ seen)) -> do
        unless (Set.notMember identifier seen) (Left Corrupt)
        old <- atTime a e rid t stored
        (updated,value) <- f old
        let v = image updated
        fact <- if workflowRev (image old) == workflowRev v then Right NoTurn else Advanced <$> latestWitness updated
        done value fact (Just (StoredRun a e (RunHead rid (n+1)) updated (Set.insert identifier seen)))
      _ -> Left Corrupt

atTime :: Authority -> Epoch -> Run -> Time -> StoredRun -> Either Failure Machine
atTime a e rid t (StoredRun owner era (RunHead r _) m _)
  | (owner,era,r,runId (image m)) /= (a,e,rid,rid) = Left Corrupt
  | t < clockFloor (image m) = Left ClockRegression
  | otherwise = Right (age t m)

-- | Verify one record against prior authority-wide indexes. Replay never
-- creates a fresh submission, samples wall time or authorizes a callback.
replay :: Monad m => Backend -> Access m -> Record -> m (Either Failure (Maybe StoredRun))
replay backend db = replayWithSeen (fmap isJust . operationAt db) backend db

-- | Auditing needs only exact prior membership, including operations that
-- never changed a run. The predicate must describe the entire verified prefix.
-- Ordinary submissions and Outcome still use the full receipt lookup.
replayWithSeen :: Monad m => (OpId -> m Bool) -> Backend -> Access m -> Record
               -> m (Either Failure (Maybe StoredRun))
replayWithSeen seen backend@(Backend a e _) db row@(Record owner era _ key op _ _ _) = do
  duplicate <- seen key
  if duplicate then pure (Left Corrupt)
    else if (owner,era) /= (a,e) then pure (Left Fenced)
    else do
      -- Never allocate on replay. A rejected start has no run.
      -- Its input validation does not depend on the unused ID.
      let restoredId = case recordHead row of
            Just (RunHead rid _) -> rid
            Nothing -> Run 1
      inputs <- facts (db { allocate = pure restoredId }) (scope op)
      case (inputs,recordHead row) of
        (NewRun rid,Just _) -> do
          existing <- runAt db rid
          case existing of
            Just _ -> pure (Left Corrupt)
            Nothing -> pure (verify backend row inputs)
        _ -> pure (verify backend row inputs)

verify :: Backend -> Record -> Facts -> Either Failure (Maybe StoredRun)
verify backend@(Backend a e _) row@(Record owner era t k op _ _ _) inputs = do
  unless ((a,e) == (owner,era)) (Left Fenced)
  validateOwner a op
  (actual,update) <- reduce backend k op inputs t
  unless (actual == row) (Left Corrupt)
  pure update

-- | Rebuild one indexed prefix. The head must come from the authoritative
-- index. Global bindings and uniqueness are checked by the driver or replay.
restoreRun :: Backend -> RunHead -> [Record] -> Either Failure StoredRun
restoreRun backend expected@(RunHead rid _) (first:rest) = do
  start <- verify backend first (NewRun rid)
  case start of
    Just r | runHead r == RunHead rid 1 -> extendRun backend r expected rest
    _ -> Left Corrupt
restoreRun _ _ [] = Left Corrupt

-- | The caller pins a program registry and an immutable history for the
-- lifetime of this prefix. Cross-run identities remain the driver's job.
-- The set in StoredRun covers both the verified prefix and each new row.
extendRun :: Backend -> StoredRun -> RunHead -> [Record] -> Either Failure StoredRun
extendRun backend@(Backend a e ps) old@(StoredRun owner era (RunHead r _) _ _)
          expected@(RunHead rid _) rows = do
  unless ((a,e) == (owner,era)) (Left Fenced)
  unless (rid == r) (Left Corrupt)
  let Start _ fmt _ _ = binding (imageOf old)
  unless (length [() | p <- ps, programFormat p == fmt] == 1) (Left Incompatible)
  restored <- foldM step old rows
  unless (runHead restored == expected) (Left Corrupt)
  pure restored
  where
    step prev row = do
      let RunHead _ n = runHead prev
      unless (recordHead row == Just (RunHead rid (n+1))) (Left Corrupt)
      update <- verify backend row (Current (Just prev))
      maybe (Left Corrupt) Right update

-- | Every possible time-only change of the advisory recommendation.
-- Wakes includes the slot, lease, sending and timer boundaries. A write
-- replaces this whole per-run schedule. No program is run by discovery.
workSchedule :: StoredRun -> [(Time,[Reason])]
workSchedule = timeline wakes hints

-- v0.8.2 verification only, never for servicing work.
legacySchedule :: StoredRun -> [(Time,[Reason])]
legacySchedule = timeline legacyWakes legacyHints

timeline :: (Image -> [Time]) -> (Image -> [Reason]) -> StoredRun -> [(Time,[Reason])]
timeline times projectReasons (StoredRun _ _ _ m _) =
  scheduleFrom times projectReasons (front m)

-- Time alone neither consumes the winning timer nor changes its tie order.
-- Keep *all* original wake rows for discovery and old SQL projections. Only
-- the earliest scheduled timer can affect next/eligible before a mutation.
scheduleFrom :: (Image -> [Time]) -> (Image -> [Reason]) -> Image -> [(Time,[Reason])]
scheduleFrom times projectReasons v =
  [(t,projectReasons (at t)) | t <- clockFloor v : Set.toAscList (Set.fromList (times v))]
  where
    first = earliestTimer (timers v)
    at t = v { clockFloor = t, timers = first, slot = unexpired t (slot v) }

-- | Consistent reads. Drivers with materialized views can implement bounded
-- index queries directly, subject to the same observation laws.
query :: forall m a. Monad m => Backend -> Access m -> Query a -> m (Observation a)
query backend db q = do
  response <- queryRaw backend db q
  -- A delayed projection can retain the complete machine after eviction.
  -- Force bounded answers, including the requested page and nested fields.
  -- ByRun explicitly hands the caller the whole history.
  case response of
    Right (Found value) -> detach q value `seq` pure response
    _ -> pure response

forceFields :: Binary a => a -> ()
forceFields x = B.length (encode x) `seq` ()

detach :: Query a -> a -> ()
detach q value = case q of
  ByRun _ -> ()
  Outcome _ -> () -- decoded from an independent receipt
  NextWork _ -> case value of
    Process trigger -> forceFields trigger
    ClaimEffect rev k -> forceFields (rev,k)
    LeaseAttempt x -> forceFields x
    CheckReceiver x -> forceFields x
    WaitUntil t -> forceFields t
    NoWork -> ()
    InspectFault -> ()
    RunComplete -> ()
  NextPlan _ -> forceFields value
  ReadTurns{} -> forceFields value
  ReadObligations{} -> forceFields value
  NextCheck{} -> forceFields value
  Reservable{} -> forceFields value
  TimerStatus{} -> forceFields value
  MessageStatus{} -> forceFields value
  Business{} -> forceFields value
  Locate{} -> forceFields value

queryRaw :: forall m a. Monad m => Backend -> Access m -> Query a -> m (Observation a)
queryRaw backend@(Backend a e _) db q = case q of
  Locate key -> do
    existing <- startAt db key
    pure $ case existing of
      Nothing -> Right NotObserved
      Just (rid,Start actual fmt _ _) | actual == key -> Right (Found (rid,fmt))
      _ -> Left Corrupt
  Business expected -> do
    existing <- startAt db (baseKey expected)
    pure $ case existing of
      Nothing -> Right NotObserved
      Just (rid,s) | s == expected -> Right (Found rid)
                   | baseKey s == baseKey expected -> Right DifferentBinding
                   | otherwise -> Left Corrupt
  ByRun rid -> readRun rid (found . image)
  Reservable rid after -> readRun rid (found . reservable after)
  NextCheck rid after -> readRun rid (found . nextCheck after . front)
  NextWork rid -> readRun rid (found . work . front)
  NextPlan rid -> readRun rid $ \m -> do
    plan <- candidate m
    found (fmap (\(p,_,_) -> p) plan)
  ReadTurns rid after n -> pageOf rid n (filter (\(Turn rev _ _ _) -> rev > after) . turns)
  ReadObligations rid after n -> pageOf rid n
    (sortOn labelOf . filter (\x -> maybe True (< labelOf x) after) . obligations)
  MessageStatus env@(Envelope _ key _ _) -> do
    old <- messageAt db key
    pure $ case old of
      Nothing -> Right NotObserved
      Just (stored@(Envelope _ actual _ _),value)
        | actual /= key -> Left Corrupt
        | env == stored -> Right (Found value)
        | otherwise -> Right DifferentBinding
  TimerStatus rid ref -> readRun rid (pure . maybe NotObserved Found . lookup ref . timers . image)
  Outcome req -> case prepare backend req of
    Left err -> pure (Left err)
    Right p -> maybe (Right NotObserved) (evidence p) <$> operationAt db (operationId p)
  where
    found :: b -> Observation b
    found = Right . Found
    labelOf (Obligation (Attempt k _) _) = k
    readRun :: Run -> (Machine -> Observation b) -> m (Observation b)
    readRun rid f = do
      current <- runAt db rid
      case current of
        Nothing -> pure (Right NotObserved)
        Just r -> do
          t <- gateTime db
          pure (atTime a e rid t r >>= f)
    pageOf :: Run -> Natural -> (Image -> [b]) -> m (Observation [b])
    pageOf rid n items
      | n == 0 = pure (Left InvalidPage)
      | otherwise = readRun rid (found . takeNatural n . items . image)

takeNatural :: Natural -> [a] -> [a]
takeNatural n = take (fromIntegral (min n (fromIntegral (maxBound :: Int))))

-- | Small-store discovery helper. An indexed adapter can use hints and wakes
-- directly. The sweep upper bound is an ID, never the number of records.
scan :: Backend -> Time -> [StoredRun] -> Maybe Cursor -> Natural -> Either Failure Page
scan (Backend a e _) t runs cursor size = do
  unless (size > 0) (Left InvalidPage)
  views <- mapM (\r -> image <$> atTime a e (runId (imageOf r)) t r) runs
  let high = maximum (Run 0 : map runId views)
  (after,through) <- case cursor of
    Nothing -> Right (Run 0,high)
    Just (Cursor f) -> do
      (owner,era,k,end) <- either (const (Left InvalidPage)) Right (unframe "cursor" f)
      unless ((owner,era) == (a,e)) (Left InvalidPage)
      pure (k,end)
  unless (after <= through && through <= high) (Left InvalidPage)
  let candidates = [Hint (runId v) rs | v <- sortOn runId views,
                     runId v > after, runId v <= through, let rs = hints v, not (null rs)]
      page = takeNatural size candidates
      continuation = case drop (length page) candidates of
        [] -> Nothing
        _ -> let Hint k _ = last page in Just (Cursor (frame "cursor" (a,e,k,through)))
      wake = case concatMap wakes views of [] -> Nothing; ts -> Just (minimum ts)
  pure (Page page continuation wake)

-- No public operation can obtain a dispatch capability or StoredRun
-- from these bytes. Only agreement with a separately verified run escapes.
freezeShadow :: StoredRun -> Either Failure BS.ByteString
freezeShadow (StoredRun a e h m seen) = do
  frozen <- freeze m
  pure (B.toStrict (encode (a,e,h,Set.toAscList seen,frozen)))

freezeChecked :: [ShadowCodec] -> Time -> Time -> StoredRun -> Either Failure BS.ByteString
freezeChecked codecs t sampled stored = do
  bytes <- freezeShadow stored
  checkEncoded codecs t sampled stored bytes
  pure bytes

compareShadow :: [ShadowCodec] -> Time -> StoredRun -> BS.ByteString -> Either Failure ()
compareShadow codecs t = compareShadowAt codecs t t

compareShadowAt :: [ShadowCodec] -> Time -> Time -> StoredRun -> BS.ByteString -> Either Failure ()
compareShadowAt codecs t sampled stored bytes = do
  expected <- freezeShadow stored
  unless (expected==bytes) (Left Corrupt)
  checkEncoded codecs t sampled stored bytes

checkEncoded :: [ShadowCodec] -> Time -> Time -> StoredRun -> BS.ByteString -> Either Failure ()
checkEncoded codecs t sampled (StoredRun a e h m seen) bytes =
  case decodeOrFail (B.fromStrict bytes) of
    Right (left,_,(owner,era,tip,keys,snapshot))
      | B.null left && (owner,era,tip,keys)==(a,e,h,Set.toAscList seen) -> do
          rebuilt <- rebuild a codecs t snapshot
          agreeAt t m rebuilt
          unless (sampled==t) (agreeAt sampled m rebuilt)
    _ -> Left Corrupt

-- Shadow-only authority indexes, initialized from the pinned cut. A
-- diagnostic never exports a decoded StoredRun or an executable decision.
data ShadowIndex = ShadowIndex !(Map.Map Run StoredRun)
  !(Map.Map B.ByteString (Run,Start)) !(Set.Set B.ByteString)
  !(Map.Map Message Run) !(Set.Set BS.ByteString)

-- The adapter may fold canonical rows, inspect inert projections and compare
-- with full replay. Neither a Machine nor a StoredRun can leave a shadow fold.
data ShadowFold = ShadowFold Backend !Time !Time !ShadowIndex

checkTyped :: StoredRun -> Either Failure ()
checkTyped (StoredRun _ _ _ m _) = typedCheck m

startShadow :: Backend -> [ShadowCodec] -> Time -> Time -> [BS.ByteString] -> [BS.ByteString]
            -> Either Failure ShadowFold
startShadow (Backend a e _) codecs cut now operations parts = do
  unless (cut<=now) (Left ClockRegression)
  let ops = Set.fromList operations
  unless (Set.size ops==length operations) (Left Corrupt)
  let empty = ShadowIndex Map.empty Map.empty Set.empty Map.empty ops
  base <- foldM (\ix bytes -> decodePart bytes >>= insertNew ix) empty parts
  pure $! ShadowFold (Backend a e programs) cut now base
  where
    programs = [Program spec | ShadowCodec spec _ _ _ _ <- codecs]
    decodePart bytes = case decodeOrFail (B.fromStrict bytes) of
      Right (left,_,tuple@(owner,era,h@(RunHead rid n),keys,frozen))
        | B.null left && owner==a && era==e && B.toStrict (encode tuple)==bytes -> do
            let seen = Set.fromList keys
            unless (Set.toAscList seen==keys && fromIntegral (Set.size seen)==n) (Left Corrupt)
            m <- rebuild a codecs cut frozen
            unless (runId (image m)==rid) (Left Corrupt)
            pure (StoredRun a e h m seen)
      _ -> Left Corrupt

insertNew :: ShadowIndex -> StoredRun -> Either Failure ShadowIndex
insertNew (ShadowIndex runs starts ownedKeys messages seen) r = do
  let v=imageOf r
      rid=runId v
      st@(Start key _ _ owned)=binding v
      added=[(k,rid) | (Envelope _ k _ _,_) <- mailbox v]
      holders=Set.fromList (map encode owned)
      mail=Map.fromList added
  unless (Map.notMember rid runs && Map.notMember (encode key) starts &&
          Set.disjoint holders ownedKeys && Map.disjoint mail messages &&
          Map.size mail==length added) (Left Corrupt)
  pure (ShadowIndex (Map.insert rid r runs) (Map.insert (encode key) (rid,st) starts)
            (Set.union holders ownedKeys) (Map.union mail messages) seen)

stepShadow :: Backend -> Time -> Time -> ShadowIndex -> Record -> Either Failure ShadowIndex
stepShadow shadow cut now (ShadowIndex runs starts ownedKeys messages seen) row = do
  let at=recordTime row
      access=Access
        { operationAt=const (Left Corrupt)
        , startAt=Right . (`Map.lookup` starts) . encode
        , resourceTaken=Right . (`Set.member` ownedKeys) . encode
        , messageAt= \k -> case Map.lookup k messages of
            Nothing -> Right Nothing
            Just rid -> maybe (Left Corrupt) (Right . Just) (Map.lookup rid runs >>= messageOf k)
        , runAt= \rid -> Right (Map.lookup rid runs)
        , allocate=Left Corrupt, gateTime=Right at }
      packed = B.toStrict . encode
      nextSeen=Set.insert (packed (recordId row)) seen
      unchanged=ShadowIndex runs starts ownedKeys messages nextSeen
  unless (at>=cut && at<=now) (Left Corrupt)
  change <- replayWithSeen (Right . (`Set.member` seen) . packed) shadow access row >>= id
  case change of
    Nothing -> pure unchanged
    Just r -> do
      let v=imageOf r
          rid=runId v
      case Map.lookup rid runs of
        Nothing -> insertNew unchanged r
        Just prior -> do
          mail <- if lastPosition (imageOf prior)==lastPosition v then Right messages
            else case newestMessage r of
              Just (Envelope target key _ _,Pending _) | target==rid && Map.notMember key messages ->
                Right (Map.insert key rid messages)
              _ -> Left Corrupt
          pure (ShadowIndex (Map.insert rid r runs) starts ownedKeys mail nextSeen)

pushShadow :: ShadowFold -> Record -> Either Failure ShadowFold
pushShadow (ShadowFold backend cut now prior) row = do
  updated <- stepShadow backend cut now prior row
  pure $! ShadowFold backend cut now updated

shadowProjections :: ShadowFold -> [(RunHead,Image,[(Time,[Reason])])]
shadowProjections (ShadowFold _ _ _ (ShadowIndex runs _ _ _ _)) =
  [(runHead r,imageOf r,workSchedule r) | r <- Map.elems runs]

compareSuffix :: Backend -> [ShadowCodec] -> Time -> Time -> Time
              -> [BS.ByteString] -> [BS.ByteString] -> [Record] -> [StoredRun] -> Either Failure ()
compareSuffix backend codecs cut now sampled operations parts suffix expected = do
  seed <- startShadow backend codecs cut now operations parts
  final <- foldM pushShadow seed suffix
  finishShadow final sampled expected

finishShadow :: ShadowFold -> Time -> [StoredRun] -> Either Failure ()
finishShadow (ShadowFold _ _ now (ShadowIndex final _ _ _ _)) sampled expected = do
  unless (now<=sampled) (Left ClockRegression)
  unless (map runHead (Map.elems final)==map runHead expected) (Left Corrupt)
  mapM_ same (zip (Map.elems final) expected)
  where
    same (r@(StoredRun _ _ _ x seen),s@(StoredRun _ _ _ y seen')) = do
      actual <- freeze x
      wanted <- freeze y
      unless (seen==seen' && actual==wanted && workSchedule r==workSchedule s) (Left Corrupt)
      agreeAt now y x
      unless (now==sampled) (agreeAt sampled y x)
