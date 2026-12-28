-- Separate process-wide reservations keep bulk opens from consuming the
-- live-run slots. Only counters and semaphores are shared across handles.
module Synaphe.Storage.PostgreSQL.Replay
  ( Flights, newFlights, bulk, optional, reserveOptional, reservePair, configureWithReserve, shared, withBytes, reserveBytes, availableBytes, configure, resizeCache, retainedBytes, freeCacheBytes ) where

import Control.Concurrent
import Control.Exception
import Data.IORef
import qualified Data.Map.Strict as Map
import Numeric.Natural (Natural)
import System.IO.Unsafe (unsafePerformIO)
import Synaphe.Storage (Run)
import qualified Synaphe.Storage.Backend as K

data Gate = Gate QSem (IORef Int)

-- Monomorphic, private and created once. No connection or business state
-- is reachable through either process gate.
{-# NOINLINE auditGate #-}
auditGate :: Gate
auditGate = unsafePerformIO (Gate <$> newQSem 2 <*> newIORef 0)
{-# NOINLINE runGate #-}
runGate :: Gate
runGate = unsafePerformIO (Gate <$> newQSem 2 <*> newIORef 0)

admit :: Gate -> IO a -> IO a -> IO a
admit (Gate sem count) reject work = mask $ \restore -> do
  ok <- atomicModifyIORef' count $ \n ->
    if n >= 66 then (n,False) else (n+1,True)
  if not ok then restore reject else
    restore (bracket_ (waitQSem sem) (signalQSem sem) work)
      `finally` atomicModifyIORef' count (\n -> (n-1,()))

bulk :: IO a -> IO a -> IO a
bulk reject action = admit auditGate reject (active action)

-- Queue before acquiring a pool, snapshot, or shared bulk permit. All
-- standalone diagnostics together can occupy at most one of the two slots.
{-# NOINLINE optionalGate #-}
optionalGate :: Gate
optionalGate = unsafePerformIO (Gate <$> newQSem 1 <*> newIORef 0)

optional :: IO a -> IO a -> IO a
optional reject action = admit optionalGate reject (bulk reject action)

type Prefix = (K.StoredRun,Integer)
type Key = (Run,Natural)
type Ticket = MVar (Maybe Prefix)
-- Publishing a lazy pair with Map.delete retains the old ticket and its
-- completed prefix after a miss, even when the serving cache is disabled.
data Active = Active !Int !(Map.Map Key Ticket)
newtype Flights = Flights (IORef Active)

newFlights :: IO Flights
newFlights = Flights <$> newIORef (Active 0 Map.empty)

-- A handle fixes authority, epoch, incarnation, registry and connection
-- source. Run step, including non-turns, identifies the immutable prefix.
-- Followers never inherit a blocking leader's transaction or clock sample.
shared :: Flights -> Key -> IO () -> IO Prefix -> IO Prefix -> IO Prefix
shared (Flights ref) key joined reject load = mask $ \restore -> do
  cell <- newEmptyMVar
  role <- atomicModifyIORef' ref $ \state@(Active n m) ->
    if n >= 128 then (state,Nothing) else case Map.lookup key m of
      Just other -> (Active (n+1) m,Just (Just other))
      Nothing -> (Active (n+1) (Map.insert key cell m),Just Nothing)
  let leave = atomicModifyIORef' ref (\(Active n m) -> (Active (n-1) m,()))
      finish result = do
        atomicModifyIORef' ref (\(Active n m) -> (Active (n-1) (Map.delete key m),()))
        putMVar cell result
  case role of
    Nothing -> restore reject
    Just (Just other) -> do
      answer <- restore (joined >> readMVar other) `finally` leave
      -- A cancelled leader cannot cancel an independent client. Elect a
      -- replacement under that client's own remaining time budget.
      maybe (restore (shared (Flights ref) key joined reject load)) pure answer
    Just Nothing -> do
      prefix <- restore (admit runGate reject (active load)) `onException` finish Nothing
      finish (Just prefix)
      pure prefix

-- Charge bulk audits, misses and retained maintenance work against a
-- process-wide estimate. Reject excess work before taking the large
-- allocation. Never queue while holding a database snapshot or row lock.
{-# NOINLINE reservations #-}
reservations :: IORef Budget
reservations = unsafePerformIO (newIORef (Budget (4*1024*1024*1024) 0 (2*1024*1024*1024) 0 0 0))

data Budget = Budget
  { capacity :: !Integer, inUse :: !Integer, residentLimit :: !Integer
  , residentUsed :: !Integer, foreground :: !Integer, operations :: !Int }

-- Include empty histories and the intervals before sizing and after scanning.
active :: IO a -> IO a
active = bracket_ (adjust 1) (adjust (-1))
  where
    adjust n = atomicModifyIORef' reservations $ \b -> (b {operations=operations b+n},())

configure :: Integer -> Integer -> IO Bool
configure scratch resident = configureWithReserve scratch resident 0

configureWithReserve :: Integer -> Integer -> Integer -> IO Bool
configureWithReserve scratch resident protected = atomicModifyIORef' reservations $ \b ->
  if scratch<=0 || resident<0 || protected<0 || protected>scratch ||
     operations b/=0 || inUse b/=0 || residentUsed b/=0
  then (b,False) else (Budget scratch 0 resident 0 protected 0,True)

availableBytes :: IO Integer
availableBytes = do
  b <- readIORef reservations
  pure (capacity b-inUse b)

retainedBytes :: IO Integer
retainedBytes = residentUsed <$> readIORef reservations

freeCacheBytes :: IO Integer
freeCacheBytes = do
  b <- readIORef reservations
  pure (residentLimit b-residentUsed b)

resizeCache :: Integer -> IO Bool
resizeCache 0 = pure True
resizeCache delta = atomicModifyIORef' reservations $ \b ->
  let changed = residentUsed b+delta
  in if changed>residentLimit b || changed<0 then (b,False) else (b {residentUsed=changed},True)

reserveBytes :: Integer -> IO (Maybe (IO ()))
reserveBytes amount = fmap (fmap snd) (reserve False amount)

reserveOptional :: Integer -> IO (Maybe (IO ()))
reserveOptional amount = fmap (fmap snd) (reserve True amount)

-- Atomically reserve two equal shares. Return one without ever dropping
-- the audit share, or release all remaining bytes. Both are idempotent.
reservePair :: Integer -> IO (Maybe (IO (),IO ()))
reservePair amount = reserve True (2*amount)

reserve :: Bool -> Integer -> IO (Maybe (IO (),IO ()))
reserve background amount = do
  outstanding <- newIORef amount
  ok <- atomicModifyIORef' reservations $ \b ->
    let cap=capacity b
        next=inUse b+amount
        protected=max (1024*1024) (foreground b)
    in if amount<0 || next>cap || (background && (amount>div cap 2 || next+protected>cap))
       then (b,False) else (b {inUse=next},True)
  let reduce target = mask_ $ do
        delta <- atomicModifyIORef' outstanding $ \n -> (min n target,n-min n target)
        atomicModifyIORef' reservations $ \b -> (b {inUse=inUse b-delta},())
  pure (if ok then Just (reduce (div amount 2),reduce 0) else Nothing)

withBytes :: Integer -> IO a -> IO a -> IO a
withBytes amount reject action = bracket (reserveBytes amount) (mapM_ id) (maybe reject (const action))
