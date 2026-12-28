{-# LANGUAGE OverloadedStrings, ScopedTypeVariables #-}
module Synaphe.Storage.PostgreSQL.SQL where

import Control.Concurrent
import Control.Exception
import Control.Monad (unless,when,void)
import Data.Binary (Binary, encode, decodeOrFail)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as BL
import Data.IORef
import Data.Int (Int64)
import qualified Data.Map.Strict as Map
import qualified Database.PostgreSQL.Simple as Q
import Database.PostgreSQL.Simple (Connection, Only(..))
import Numeric.Natural (Natural)
import Synaphe (Time)
import Synaphe.Storage
import qualified Synaphe.Storage.Backend as K
import qualified Synaphe.Storage.PostgreSQL.Cache as Cache
import qualified Synaphe.Storage.PostgreSQL.Replay as Replay

type Bytes = BS.ByteString
data Clock = Manual | Sampled String (IO Time)
data Phase = Prepare | ReadSnapshot | Reconstruct | LocalTurn | Admission | Backoff | Protect | InstallBatch | Commit | Acknowledge deriving (Eq,Show)
data Proof = NoCommit | Unresolved | Committed deriving (Eq,Show)
data Incident = Incident { phase :: Phase, cause :: Failure, sqlState :: Maybe Bytes
                         , proof :: Proof, retries :: Int } deriving (Eq,Show)
data RetryBudget = RetryBudget { maxAttempts :: Int, budgetMicros :: Int } deriving (Eq,Show)
defaultBudget :: RetryBudget
defaultBudget = RetryBudget 33 6000000

-- Starts have no run prefix. Serialize one business key locally before it
-- can fill the pool with requests for the same missing SQL guard.
data TurnKey = OnBusiness Bytes | OnRun Run deriving (Eq,Ord)
data Trace = Joining Run | Copied Run Int | WaitingTurn | Sampling Run | Checking Run | Rebuild Run Int | Extend Run Int | RetryHead | RetryLane | Candidates Int
           | Reserved Int Int64 | RetryContention | Protected String deriving (Eq,Show)
data Stop = Stop Failure (Maybe Bytes) deriving Show
instance Exception Stop
stop :: Failure -> IO a
stop f = throwIO (Stop f Nothing)
checked :: Either Failure a -> IO a
checked = either stop pure

classify :: Bytes -> Failure
classify code
  | code `elem` ["40001","40P01","55P03"] = Contended
  | code `elem` ["42P01","42703","3F000","42883"] = SchemaMismatch
  | code == "42501" = Unauthorized
  | code == "53100" = StorageFull
  | code == "2200H" = Exhausted
  | BS.take 2 code == "23" = ConstraintViolation
  | BS.take 2 code == "58" = StorageIO
  | otherwise = Unavailable

-- Cancellation propagates. Only known synchronous storage errors cross the port.
capture :: IO a -> IO (Either Stop a)
capture io = (Right <$> io) `catches`
  [ Handler (\err -> pure (Left err))
  , Handler (\(_ :: IOException) -> pure (Left (Stop StorageIO Nothing)))
  , Handler (\(_ :: Q.ResultError) -> pure (Left (Stop Corrupt Nothing)))
  , Handler (\(_ :: Q.QueryError) -> pure (Left (Stop SchemaMismatch Nothing)))
  , Handler (\(_ :: Q.FormatError) -> pure (Left (Stop Incompatible Nothing)))
  , Handler (\err -> let code = Q.sqlState err in pure (Left (Stop (classify code) (if BS.null code then Nothing else Just code)))) ]
attempt :: IO a -> IO (Either Failure a)
attempt io = either (\(Stop f _) -> Left f) Right <$> capture io

pack :: Binary a => a -> Bytes
pack = BL.toStrict . encode
blob :: Binary a => a -> Q.Binary Bytes
blob = Q.Binary . pack
keyBytes :: Binary a => a -> IO (Q.Binary Bytes)
keyBytes k = do
  let bytes = pack k
  when (BS.length bytes > 1500) (stop Exhausted)
  pure (Q.Binary bytes)
unpack :: Binary a => Bytes -> IO a
unpack bytes = case decodeOrFail (BL.fromStrict bytes) of
  Right (rest,_,x) | BL.null rest && pack x == bytes -> pure x
  _ -> stop Corrupt
number :: Natural -> IO Int64
number n | n > fromIntegral (maxBound :: Int64) = stop Exhausted
         | otherwise = pure (fromIntegral n)
natural :: Int64 -> IO Natural
natural i | i < 0 = stop Corrupt
          | otherwise = pure (fromIntegral i)
single :: [a] -> IO a
single [x] = pure x
single [] = stop Incomplete
single _ = stop Corrupt
optional :: [a] -> IO (Maybe a)
optional [] = pure Nothing
optional rows = Just <$> single rows
one :: IO Int64 -> IO ()
one m = m >>= \n -> unless (n == 1) (stop Incomplete)
exec :: Connection -> Q.Query -> IO ()
exec db = void . Q.execute_ db

-- Handles own their sessions. A failed operation destroys the connection,
-- including on asynchronous interruption or an unresolved COMMIT.
-- Keep shared views on one account. The finalizer retains only the
-- numeric charge, never a run, handle, connection or registry.
data CacheSlot = CacheSlot !(MVar Cache.Cache) !(IORef Integer)

newCache :: Cache.Cache -> IO CacheSlot
newCache budget = do
  var <- newMVar (Cache.cleared budget)
  charge <- newIORef 0
  _ <- mkWeakMVar var (readIORef charge >>= void . Replay.resizeCache . negate)
  pure (CacheSlot var charge)

readCache :: PostgreSQL -> IO Cache.Cache
readCache store = case cache store of CacheSlot var _ -> readMVar var

-- A point-in-time allowance guides which intermediate prefix to retain.
-- The atomic process ledger still decides installation after concurrent work.
cacheAllowance :: PostgreSQL -> IO Cache.Cache
cacheAllowance db = do
  old <- readCache db
  room <- Replay.freeCacheBytes
  pure (Cache.within (Cache.estimated old + room) old)

-- A sample of this live handle. Requested heads belong to the caller's
-- snapshot. Concurrent activity may change placement immediately afterwards.
data CachePlacement = CachePlacement
  { residentHeads :: [(K.RunHead,Integer)], omittedHeads :: [K.RunHead]
  , differentHeads :: [(K.RunHead,K.RunHead)], residualBytes :: Integer
  } deriving (Eq,Show)

cachePlacement :: PostgreSQL -> [K.RunHead] -> IO CachePlacement
cachePlacement store requested = case cache store of
  CacheSlot var _ -> withMVar var $ \current -> do
    free <- Replay.freeCacheBytes
    let entries=Cache.selectedHeads current
        resident=Map.fromList [(rid,h) | (h@(K.RunHead rid _),_)<-entries]
        omitted=[h | h@(K.RunHead rid _)<-requested, Map.notMember rid resident]
        different=[(want,have) | want@(K.RunHead rid _)<-requested,
                                 Just have<-[Map.lookup rid resident], want/=have]
    pure (CachePlacement entries omitted different (min free (Cache.remainingBytes current)))

updateCache :: PostgreSQL -> (Cache.Cache -> Cache.Cache) -> IO ()
updateCache store f = case cache store of
  CacheSlot var charge -> modifyMVarMasked_ var $ \old -> do
    room <- Replay.freeCacheBytes
    let used = Cache.estimated old
        limit = used + room
        next = Cache.policyOf old (Cache.within limit (f (Cache.within limit old)))
        size = Cache.estimated next
    ok <- Replay.resizeCache (size-used)
    if ok then writeIORef charge size >> pure next else pure old

configureRecovery :: Integer -> Integer -> IO Bool
configureRecovery = Replay.configure

-- Scratch, cache, then the headroom to preserve when admitting diagnostics.
configureRecoveryWithReserve :: Integer -> Integer -> Integer -> IO Bool
configureRecoveryWithReserve = Replay.configureWithReserve

data Pool = Pool Bytes QSem (MVar (Maybe [Connection]))
data PostgreSQL = PG
  { pool :: Pool, backendOf :: K.Backend, clockOf :: Clock
  , aid :: Int64, incarnation :: Bytes, width :: Int
  , flights :: Replay.Flights, cache :: CacheSlot
  , traceStep :: Trace -> IO (), rotation :: IORef Int
  , queues :: Maybe (MVar (Map.Map TurnKey (MVar (),Int)))
  , ordinary :: QSem, policy :: RetryBudget, priorFences :: Map.Map Run Fence }

withBudget :: RetryBudget -> PostgreSQL -> PostgreSQL
withBudget limits store = store { policy = limits }

withCapacity :: PostgreSQL -> IO a -> IO a
withCapacity store io = do
  let gate = ordinary store
  bracket_ (waitQSem gate) (signalQSem gate) io

newPool :: Bytes -> IO Pool
newPool dsn = Pool dsn <$> newQSem 16 <*> newMVar (Just [])
close :: PostgreSQL -> IO ()
close db = closePool (pool db) `finally` updateCache db (const Cache.empty)

withAudit :: IO a -> IO a
withAudit = Replay.bulk (stop Contended)
closePool :: Pool -> IO ()
closePool (Pool _ _ var) = do
  old <- swapMVar var Nothing
  mapM_ (mapM_ Q.close) old

connect :: Bytes -> IO Connection
connect dsn = bracketOnError (Q.connectPostgreSQL dsn) Q.close $ \db -> do
  exec db "SET search_path = pg_catalog, synaphe08, pg_temp"
  exec db "SET synchronous_commit = on"
  exec db "SET lock_timeout = '4s'"
  exec db "SET statement_timeout = '20s'"
  pure db

connection :: Pool -> (Connection -> IO a) -> IO a
connection (Pool dsn slots var) action = bracket_ (waitQSem slots) (signalQSem slots) $
  mask $ \restore -> do
    existing <- modifyMVar var $ \s -> case s of
      Nothing -> stop Unavailable
      Just [] -> pure (s,Nothing)
      Just (x:xs) -> pure (Just xs,Just x)
    db <- maybe (connect dsn) pure existing
    result <- restore (action db) `onException` Q.close db
    keep <- modifyMVar var $ \s -> case s of
      Just xs -> pure (Just (db:xs),True)
      Nothing -> pure (Nothing,False)
    unless keep (Q.close db)
    pure result

clockName :: Clock -> Bytes
clockName Manual = pack (Nothing :: Maybe String)
clockName (Sampled name _) = pack (Just name)
sample :: PostgreSQL -> Time -> IO Time
sample store t = case clockOf store of
  Manual -> pure t
  Sampled _ readClock -> do
    now <- readClock
    when (now < t) (stop ClockRegression)
    _ <- number now
    pure now

-- SQL uses exact binary equality. Run numbers are never used as commit offsets.
type Tip = (Int,Int64,Int64,Int64)
directory :: PostgreSQL -> Connection -> IO [Tip]
directory store db = do
  heads <- Q.query db "SELECT lane,pos,height,tick FROM lane WHERE aid=? ORDER BY lane" (Only (aid store))
  unless ([i | (i,_,_,_) <- heads] == [1..width store]) (stop Incomplete)
  pure heads

header :: PostgreSQL -> Connection -> Q.Query -> IO Time
header = headerFor True

headerFor :: Bool -> PostgreSQL -> Connection -> Q.Query -> IO Time
headerFor = headerVersion 3

headerVersion :: Int -> Bool -> PostgreSQL -> Connection -> Q.Query -> IO Time
headerVersion expected requireServing store db lock = do
  let K.Backend a (Epoch e) _ = backendOf store
  (name,uid,era,domain,manual,k,serving,valid) <- Q.query db
    ("SELECT identity_bytes,incarnation::text,epoch,clock_domain,manual_tick,lane_count,mode='serving',\
     \ version=? AND current_setting('fsync')='on' AND current_setting('synchronous_commit')='on'\
     \ AND NOT pg_is_in_recovery() FROM authority WHERE aid=?" <> lock)
    (expected,aid store) >>= single
  epoch <- natural era
  unless (name == pack a && uid == incarnation store && e == epoch && serving == requireServing) (stop Fenced)
  unless (valid && domain == clockName (clockOf store) && k == width store) (stop Incompatible)
  case (clockOf store,manual) of
    (Manual,Just t) -> natural t
    (Sampled _ _,Nothing) -> pure 0
    _ -> stop Incompatible

snapshot :: PostgreSQL -> (Connection -> Time -> [Tip] -> IO a) -> IO a
snapshot store action = withCapacity store (evidenceSnapshot store action)

-- Ordinary readers and writers share fourteen places. Only a historical
-- Outcome lookup can bypass that gate. The physical limit is still sixteen.
evidenceSnapshot :: PostgreSQL -> (Connection -> Time -> [Tip] -> IO a) -> IO a
evidenceSnapshot store action = connection (pool store) $ \db -> do
  exec db "BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY"
  t <- header store db ""
  heads <- directory store db
  latest <- natural (maximum [v | (_,_,_,v) <- heads])
  case clockOf store of
    Manual -> when (latest > t) (stop ClockRegression)
    _ -> pure ()
  result <- action db (max t latest) heads
  exec db "COMMIT"
  pure result

-- Collapse redundant same-handle races between preflight and installation.
-- References count both the active writer and its waiters. The entry is
-- retired on last release, including cancellation while waiting. No SQL
-- session is held in the queue. Other handles still race at the DB gate.
withTurn :: PostgreSQL -> K.Scope -> Maybe K.StoredRun -> (Maybe K.StoredRun -> IO a) -> IO a
withTurn store@PG{queues=Just gates} scope loaded use =
  case (scope,loaded) of
    (K.Starting key _,_) -> do
      Q.Binary bytes <- keyBytes key
      locked (OnBusiness bytes) (use loaded)
    (_,Just old) -> do
      let K.RunHead rid n = K.runHead old
      locked (OnRun rid) $ do
        recent <- fmap fst . Cache.lookupRun rid <$> readCache store
        case recent of
          Just r | K.RunHead _ m <- K.runHead r, m >= n -> use recent
          _ -> use loaded
    _ -> use loaded
  where
    locked key action = bracket (register key) (unregister key) $ \gate ->
      traceStep store WaitingTurn >> withMVar gate (const action)
    register key = modifyMVar gates $ \entries -> do
      (gate,count) <- case Map.lookup key entries of
        Just item -> pure item
        Nothing -> do g <- newMVar (); pure (g,0)
      pure (Map.insert key (gate,count+1) entries,gate)
    unregister key _ = modifyMVar_ gates $ \entries -> pure (Map.update dec key entries)
    dec (g,count) = if count == 1 then Nothing else Just (g,count-1)
withTurn _ _ loaded use = use loaded
