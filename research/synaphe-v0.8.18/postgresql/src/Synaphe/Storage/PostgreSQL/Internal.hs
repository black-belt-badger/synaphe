{-# LANGUAGE GeneralizedNewtypeDeriving, GADTs, OverloadedStrings, RankNTypes, ScopedTypeVariables #-}
module Synaphe.Storage.PostgreSQL.Internal where

import Control.Concurrent (newQSem,newMVar)
import Control.Exception
import Control.Monad (foldM, forM_, unless, when)
import Data.Binary (Binary)
import Data.IORef
import Data.Int (Int64)
import qualified Data.ByteString as BS
import Data.List (sort, sortOn)
import Data.Ord (Down(..))
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Data.String (fromString)
import qualified Database.PostgreSQL.Simple as Q
import Database.PostgreSQL.Simple (Connection, Only(..))
import Paths_synaphe_postgresql (getDataFileName)
import Synaphe (Time)
import Synaphe.Storage
import qualified Synaphe.Storage.Backend as K
import Synaphe.Storage.Conformance (Loss(..))
import qualified Synaphe.Storage.PostgreSQL.Cache as Cache
import qualified Synaphe.Storage.PostgreSQL.Replay as Replay
import Synaphe.Storage.PostgreSQL.Lineage
import Synaphe.Storage.PostgreSQL.Policy
import Synaphe.Storage.PostgreSQL.SQL
import Synaphe.Storage.PostgreSQL.Work

data Boundary = BeforeSQLCommit | AfterSQLCommit deriving (Eq,Show)
data Lost = Lost deriving Show
instance Exception Lost

-- An explicit provisioning action. Opening an existing store never runs DDL.
installSchema :: Bytes -> IO (Either AdminFailure ())
installSchema dsn = administer $ \meter -> bracket (connect dsn) Q.close $ \db -> do
  ddl <- getDataFileName "schema.sql" >>= readFile
  mark meter InstallBatch
  exec db "BEGIN"
  exec db (fromString ddl)
  installLineage db
  installActivationTable db
  one $ Q.execute db "INSERT INTO provisioning(singleton,ddl) VALUES(true,?)" (Only (blob ddl))
  commitSQL meter db

installLineage :: Connection -> IO ()
installLineage db = do
  ddl <- getDataFileName "lineage.sql" >>= readFile
  exec db (fromString ddl)

installActivationTable :: Connection -> IO ()
installActivationTable db = do
  ddl <- getDataFileName "handover.sql" >>= readFile
  exec db (fromString ddl)
  one $ Q.execute db "INSERT INTO handover_install(singleton,ddl) VALUES(true,?)" (Only (blob ddl))

-- An exact receipt installed atomically with the DDL. Requires the same
-- trusted schema owner as activation. Absence never licenses a blind rerun.
checkSchema :: Bytes -> IO (Either Failure ())
checkSchema dsn = attempt $ bracket (connect dsn) Q.close $ \db -> do
  ddl <- getDataFileName "schema.sql" >>= readFile
  Only bytes <- Q.query_ db "SELECT ddl FROM provisioning WHERE singleton" >>= single
  unless (pack ddl == bytes) (stop SchemaMismatch)

initialize :: Bytes -> K.Backend -> Clock -> Int -> IO (Either AdminFailure PostgreSQL)
initialize dsn backend@(K.Backend a (Epoch e) _) clock k = administer $ \meter -> do
  unless (k >= 1 && k <= 64) (stop Incompatible)
  name <- keyBytes a
  era <- number e
  let manual = case clock of Manual -> Just (0::Int64); _ -> Nothing
  bracketOnError (newPool dsn) closePool $ \p -> connection p $ \db -> do
    mark meter InstallBatch
    exec db "BEGIN"
    (i,uid) <- Q.query db
      "INSERT INTO authority(version,identity_bytes,epoch,mode,clock_domain,manual_tick,lane_count) \
      \ VALUES(3,?,?,'serving',?,?,?) RETURNING aid,incarnation::text"
      (name,era,Q.Binary (clockName clock),manual,k) >>= single
    n <- Q.execute db "INSERT INTO lane(aid,lane) SELECT ?,generate_series(1,?::int)" (i,k)
    unless (n == fromIntegral k) (stop Incomplete)
    one $ Q.execute db "INSERT INTO lineage VALUES(?,?::uuid,0,0,?)" (i,uid,Q.Binary (seed uid))
    store <- make p backend clock i uid k
    _ <- header store db ""
    commitSQL meter db
    pure store

make :: Pool -> K.Backend -> Clock -> Int64 -> Bytes -> Int -> IO PostgreSQL
make p b clock i uid k = PG p b clock i uid k <$> Replay.newFlights <*> newCache Cache.empty <*> pure (const (pure ())) <*> newIORef 0
  <*> (Just <$> newMVar Map.empty) <*> newQSem 14 <*> pure defaultBudget <*> pure Map.empty

resumePoint :: PostgreSQL -> IO (Either Failure ResumePoint)
resumePoint store = attempt $ withAudit $ snapshot store $ \db t heads -> do
  (Audit history _ _ _ _,_) <- audit store db t heads
  pure (ResumePoint (pack history))

restoreManifest :: PostgreSQL -> Deployment -> IO (Either Failure Manifest)
restoreManifest store release = attempt $ withAudit $ snapshot store $ \db t heads -> do
  checkAllocator db
  (verified,_) <- audit store db t heads
  makeManifest store release verified

reopen :: Bytes -> K.Backend -> Clock -> IO (Either Failure PostgreSQL)
reopen dsn backend clock = openChecked dsn backend clock (\_ _ -> pure ())

-- Only for comparisons under continuous custody. Restores use isolated
-- verification and openActivated with the retained external manifest.
reopenAtPoint :: Bytes -> K.Backend -> Clock -> Maybe ResumePoint -> IO (Either Failure PostgreSQL)
reopenAtPoint _ _ _ Nothing = pure (Left Incomplete)
reopenAtPoint dsn backend clock (Just required) =
  openWith True Cache.empty dsn backend clock $ \_ (Audit history _ _ _ _) ->
    unless (ResumePoint (pack history) == required) (stop Incomplete)

openChecked :: Bytes -> K.Backend -> Clock -> (PostgreSQL -> Audit -> IO ()) -> IO (Either Failure PostgreSQL)
openChecked = openWith False Cache.empty

-- The host selects an estimated per-handle heap allowance. A zero
-- allowance disables retention. The normal reconstruction checks remain.
reopenWithCache :: Integer -> Bytes -> K.Backend -> Clock -> IO (Either Failure PostgreSQL)
reopenWithCache bytes dsn backend clock =
  openWith False (Cache.budgeted bytes) dsn backend clock (\_ _ -> pure ())

-- Both APIs keep the entire authority audit. Hints affect residency only.
reopenWithHints :: Integer -> [Run] -> Bytes -> K.Backend -> Clock -> IO (Either Failure PostgreSQL)
reopenWithHints bytes hints dsn backend clock =
  openWith False (Cache.hinted bytes hints) dsn backend clock (\_ _ -> pure ())

reopenWithSharedCache :: Integer -> [Run] -> Bytes -> K.Backend -> Clock -> IO (Either Failure PostgreSQL)
reopenWithSharedCache bytes hints dsn backend clock =
  openWith False (Cache.sharedBudget bytes hints) dsn backend clock (\_ _ -> pure ())

openWith :: Bool -> Cache.Cache -> Bytes -> K.Backend -> Clock -> (PostgreSQL -> Audit -> IO ()) -> IO (Either Failure PostgreSQL)
openWith full budget dsn backend clock verify = fmap (fmap fst) $
  openAudited full budget dsn backend clock (\db _ a _ -> verify db a)

-- An observer may compare a candidate with this exact audit. Only the
-- independently verified state primes the serving handle.
openAudited :: Bool -> Cache.Cache -> Bytes -> K.Backend -> Clock
            -> (PostgreSQL -> Connection -> Audit -> Replay -> IO a)
            -> IO (Either Failure (PostgreSQL,a))
openAudited full budget dsn backend@(K.Backend a _ _) clock verify = attempt $ withAudit $
  bracketOnError (newPool dsn) closePool $ \p -> do
    (i,uid,k) <- connection p $ \db -> Q.query db
      "SELECT aid,incarnation::text,lane_count FROM authority WHERE identity_bytes=?" (Only (blob a)) >>= single
    raw <- make p backend clock i uid k
    slotRef <- newCache budget
    let store = raw { cache = slotRef }
    effective <- cacheAllowance store
    -- Retain scratch through the observer, snapshot commit and installation.
    bracket (newIORef (pure ())) (\ref -> readIORef ref >>= id) $ \charge -> do
      (fences,warm,observed) <- snapshot store $ \db t heads -> do
        checkAllocator db
        weight <- auditWeight store db heads
        mask_ $ Replay.reserveBytes weight >>= maybe (stop Contended) (writeIORef charge)
        (replay,prefixes) <- if full then scanWith True True False effective Set.empty store db t heads
                            else streamWith True effective store db t heads
        actual@(Audit _ _ _ _ revoked) <- readAudit store db replay
        observed <- verify store db actual replay
        pure (revoked,prefixes,observed)
      updateCache store (const warm)
      pure (store {priorFences=fences},observed)

-- Check a postcondition on the primary. None of these functions claims
-- that this caller, rather than a competing administrator, caused it.
checkInitialized :: Bytes -> K.Backend -> Clock -> Int -> IO (Either Failure PostgreSQL)
checkInitialized dsn backend clock k = do
  result <- reopen dsn backend clock
  case result of
    Right db | width db /= k -> close db >> pure (Left Incompatible)
    _ -> pure result

clockAtLeast :: PostgreSQL -> Time -> IO (Either Failure Bool)
clockAtLeast store t = attempt $ withCapacity store $ connection (pool store) $ \db -> do
  exec db "BEGIN ISOLATION LEVEL READ COMMITTED"
  now <- checkManual store db " FOR SHARE"
  exec db "COMMIT"
  pure (now >= t)

checkManual :: PostgreSQL -> Connection -> Q.Query -> IO Time
checkManual store db lock = do
  case clockOf store of
    Sampled _ _ -> stop Incompatible
    Manual -> pure ()
  old <- header store db lock
  heads <- directory store db
  latest <- natural (maximum [v | (_,_,_,v) <- heads])
  when (old < latest) (stop ClockRegression)
  pure old

advanceTo :: PostgreSQL -> Time -> IO (Either AdminFailure ())
advanceTo store t = administer $ \meter -> withCapacity store $ connection (pool store) $ \db -> do
  mark meter Protect
  exec db "BEGIN ISOLATION LEVEL READ COMMITTED"
  old <- checkManual store db " FOR UPDATE"
  when (t < old) (stop ClockRegression)
  new <- number t
  mark meter InstallBatch
  one $ Q.execute db "UPDATE authority SET manual_tick=? WHERE aid=?" (new,aid store)
  commitSQL meter db

-- Capture only an immutable head and binding in the caller's snapshot.
-- Admission, waiting and verification happen after its SQL session is free.
fetchRun :: PostgreSQL -> Connection -> Run -> IO (IO (Maybe K.StoredRun))
fetchRun store db rid@(Run n) = do
  i <- number n
  found <- Q.query db "SELECT step,business,binding FROM run WHERE aid=? AND rid=?" (aid store,i) >>= optional
  case found of
    Nothing -> pure (pure Nothing)
    Just (headNo,key,body) -> do
      h <- natural headNo
      let verify run = do
            let s@(Start k _ _ _) = binding (K.imageOf run)
            unless (K.runHead run == K.RunHead rid h && body == pack s && key == pack k) (stop Corrupt)
          cached = Cache.lookupRun rid <$> readCache store
          hit run size = do
            verify run
            traceStep store (Extend rid 0)
            updateCache store (Cache.admit run size)
            pure (run,size)
          lead = do
            current <- cached
            case current of
              Just (run,w) | K.RunHead _ k <- K.runHead run, k==h -> hit run w
              _ -> do
                let (start,base,weight) = case current of
                      Just (run,w) | K.RunHead _ k <- K.runHead run, k<h -> (k,Just run,w)
                      _ -> (0,Nothing,0)
                traceStep store (maybe Rebuild (const Extend) base rid (fromIntegral (h-start)))
                policyAtMiss <- Cache.residentPolicy rid <$> cacheAllowance store
                Replay.withBytes (toInteger (h-start)*8192) (stop Contended) $ do
                  let retained = case base of
                        Just old | Cache.sharesBudget policyAtMiss && Cache.fits policyAtMiss start weight -> Just (old,weight)
                        _ -> Nothing
                  (run,size,candidate) <- pages policyAtMiss i h start base weight retained
                  verify run
                  -- No provisional page escapes a failed reconstruction.
                  updateCache store (Cache.verifiedMiss (h-start) run size candidate)
                  pure (run,size)
      pure $ do
        current <- cached
        (run,_) <- case current of
          Just (old,w) | K.runHead old == K.RunHead rid h -> hit old w
          _ -> Replay.shared (flights store) (rid,h) (traceStep store (Joining rid)) (stop Contended) lead
        verify run
        pure (Just run)
  where
    -- Every page is bounded by the original step. Rows are immutable, the
    -- full contiguous sequence is proved by extendRun, and snapshot checks
    -- the incarnation on every page. Never page a live global replay order.
    pages budget i through after base weight candidate = do
      let end = min through (after+512)
      lo <- number after
      hi <- number end
      rows <- snapshot store $ \conn _ _ -> Q.query conn
        "SELECT op,step,body FROM receipt WHERE aid=? AND rid=? AND step>? AND step<=? ORDER BY step"
        (aid store,i,lo,hi)
      unless (length rows == fromIntegral (end-after)) (stop Incomplete)
      traceStep store (Copied rid (length rows))
      records <- mapM (\(op,step,payload) -> do
        row <- checked (K.decodeRecord payload)
        pos <- natural step
        unless (pack (K.recordId row) == op && K.recordHead row == Just (K.RunHead rid pos)) (stop Corrupt)
        pure row) rows
      let extend previous point batch = checked $ case previous of
            Nothing -> K.restoreRun (backendOf store) (K.RunHead rid point) batch
            Just old -> K.extendRun (backendOf store) old (K.RunHead rid point) batch
          sizes = drop 1 (scanl (\w (_,_,bytes) -> w + toInteger (BS.length bytes)) weight rows)
          size = last sizes
          fitting = takeWhile (uncurry (Cache.fits budget)) (zip [after+1..] sizes)
      -- Split only the page crossing the cap. Even a small single-page
      -- overflow can recover the greatest fitting validated intermediate.
      (run,next) <- if Cache.keepsBase budget && not (Cache.fits budget end size) &&
                        after < end && not (null fitting)
        then do
          let (point,bytes) = last fitting
              (left,right) = splitAt (length fitting) records
          prefix <- extend base point left
          result <- extend (Just prefix) end right
          pure (result,Just (prefix,bytes))
        else do
          result <- extend base end records
          let keep = if Cache.keepsBase budget && Cache.fits budget end size
                     then Just (result,size) else candidate
          keep `seq` pure (result,keep)
      size `seq` if end==through then pure (run,size,next)
                  else pages budget i through end (Just run) size next


guarded :: PostgreSQL -> Maybe K.StoredRun -> Connection -> Run -> IO (Maybe K.StoredRun)
guarded store prepared db rid@(Run n) = do
  i <- number n
  actual <- Q.query db "SELECT step FROM run WHERE aid=? AND rid=? FOR UPDATE" (aid store,i) >>= optional
  traceStep store (Protected "run")
  case (actual,prepared) of
    (Nothing,Nothing) -> pure Nothing
    (Just (Only h),Just run) -> do
      j <- natural h
      unless (K.runHead run == K.RunHead rid j) (throwIO Changed)
      pure (Just run)
    _ -> throwIO Changed

messageRun :: PostgreSQL -> Connection -> Message -> IO (Maybe Run)
messageRun store db k = do
  row <- Q.query db "SELECT rid FROM inbox WHERE aid=? AND message=?" (aid store,blob k) >>= optional
  traverse (\(Only i) -> Run <$> natural i) row

-- Protect absence as well as presence. The subsequent fact query must be
-- a separate READ COMMITTED statement, even after ON CONFLICT waited.
protect :: PostgreSQL -> Connection -> String -> Q.Binary Bytes -> IO ()
protect store db kind value = do
  let params = (aid store,kind,value)
  _ <- Q.execute db "INSERT INTO guard VALUES(?,?,?) ON CONFLICT DO NOTHING" params
  Only True <- Q.query db "SELECT true FROM guard WHERE aid=? AND kind=? AND key_bytes=? FOR UPDATE" params >>= single
  traceStep store (Protected kind)

access :: PostgreSQL -> Connection -> Bool -> IO Time -> (Run -> IO (Maybe K.StoredRun)) -> K.Access IO
access store db writing gate load = K.Access
  { K.operationAt = \k -> do
      key <- lock "operation" k
      row <- Q.query db "SELECT body FROM receipt WHERE aid=? AND op=?" (a,key) >>= optional
      traverse (checked . K.decodeRecord . fromOnly) row
  , K.startAt = \k -> do
      key <- lock "business" k
      old <- Q.query db "SELECT rid,binding FROM run WHERE aid=? AND business=?" (a,key) >>= optional
      traverse (\(i,bytes) -> (,) <$> (Run <$> natural i) <*> unpack bytes) old
  , K.resourceTaken = \k -> do
      key <- lock "resource" k
      Only yes <- Q.query db "SELECT EXISTS(SELECT FROM owner WHERE aid=? AND resource=?)" (a,key) >>= single
      pure yes
  , K.messageAt = \k -> do
      _ <- lock "message" k
      row <- messageRun store db k
      traverse (\rid -> do
        run <- load rid >>= maybe (stop Incomplete) pure
        maybe (stop Incomplete) pure (K.messageOf k run)) row
  , K.runAt = load
  , K.allocate = do
      unless writing (stop Corrupt)
      Only i <- Q.query_ db "SELECT nextval('synaphe08.run_rid_seq')" >>= single
      Run <$> natural i
  , K.gateTime = gate
  }
  where
    a = aid store
    lock :: Binary k => String -> k -> IO (Q.Binary Bytes)
    lock kind k = do
      bytes <- keyBytes k
      when writing (protect store db kind bytes)
      pure bytes

preflight :: Meter -> PostgreSQL -> Request a -> K.Prepared a -> IO (Either (Write a) (Maybe K.StoredRun))
preflight meter store req p = do
  resume <- snapshot store $ \db _ _ -> do
    historical <- K.query (backendOf store) (access store db False (stop Corrupt) (const (stop Corrupt))) (Outcome req) >>= checked
    case historical of
      Found value -> pure (pure (Left (Replayed value)))
      DifferentBinding -> pure (pure (Left BindingConflict))
      Retired -> stop Incomplete
      NotObserved -> do
        action <- case K.scopes p of
          K.Starting _ _ -> pure (pure Nothing)
          K.OnRun rid -> fetchRun store db rid
          K.Admitting k rid -> messageRun store db k >>= fetchRun store db . maybe rid id
        pure (mark meter Reconstruct >> (Right <$> action))
  resume

data SlotReservation = SlotReservation Int Int64 Int64
reserve :: PostgreSQL -> Connection -> Time -> IORef (Maybe SlotReservation) -> IO Time
reserve store db base ref = do
  -- Semantic locks precede the append lock. Only the journals are interchangeable.
  -- Keep the blocking one-journal path as the serial reference.
  (lane,pos) <- if width store == 1
    then Q.query db "SELECT lane,pos FROM lane WHERE aid=? AND lane=1 FOR UPDATE"
           (Only (aid store)) >>= single
    else do
      start <- atomicModifyIORef' (rotation store) (\n -> ((n+1) `mod` width store,n+1))
      picked <- Q.query db
        "SELECT lane,pos FROM lane WHERE aid=? ORDER BY (lane<?),lane LIMIT 1 FOR UPDATE SKIP LOCKED"
        (aid store,start) >>= optional
      case picked of
        Just item -> pure item
        Nothing -> directory store db >> throwIO Saturated
  -- New statement after the last wait. Include all committed tips, even
  -- those with a newer version being installed by a concurrent transaction.
  heads <- directory store db
  let height = maximum [h | (_,_,h,_) <- heads]
  when (pos == maxBound || height == maxBound) (stop Exhausted)
  latest <- natural (maximum [t | (_,_,_,t) <- heads])
  case clockOf store of
    Manual -> when (base < latest) (stop ClockRegression)
    _ -> pure ()
  t <- sample store (max base latest)
  traceStep store (Reserved lane (pos+1))
  writeIORef ref (Just (SlotReservation lane (pos+1) (height+1)))
  pure t

install :: Connection -> Int64 -> SlotReservation -> Command a -> K.Batch a -> IO Integer
install db a (SlotReservation lane pos height) cmd batch = do
  let row = K.record batch
      encoded = K.encodeRecord row
  (rid,step) <- case K.changedRun batch of
    Nothing -> pure (Nothing,Nothing)
    Just run -> do
      let K.RunHead (Run i) j = K.runHead run
          start@(Start k _ _ rs) = binding (K.imageOf run)
      r <- number i
      h <- number j
      if h == 1 then do
          one $ Q.execute db "INSERT INTO run VALUES(?,?,?,?,?)" (a,r,blob k,blob start,h)
          forM_ rs $ \res -> one $ Q.execute db "INSERT INTO owner VALUES(?,?,?)" (a,blob res,r)
        else one $ Q.execute db "UPDATE run SET step=? WHERE aid=? AND rid=? AND step=?" (h,a,r,h-1)
      case cmd of
        Admit (Envelope _ key _ _) | Inserted _ <- K.answer batch ->
          one $ Q.execute db "INSERT INTO inbox VALUES(?,?,?)" (a,blob key,r)
        _ -> pure ()
      pure (Just r,Just h)
  t <- number (K.recordTime row)
  one $ Q.execute db
    "INSERT INTO receipt(aid,lane,pos,op,body,tick,height,rid,step) VALUES(?,?,?,?,?,?,?,?,?)"
    (a,lane,pos,blob (K.recordId row),Q.Binary encoded,t,height,rid,step)
  forM_ (K.changedRun batch) (installWork db a)
  one $ Q.execute db "UPDATE lane SET pos=?,height=?,tick=? WHERE aid=? AND lane=? AND pos=?"
    (pos,height,t,a,lane,pos-1)
  exec db "SET CONSTRAINTS ALL IMMEDIATE"
  pure (toInteger (BS.length encoded))

submitDetailed :: PostgreSQL -> Request a -> IO (Write a, Maybe Incident)
submitDetailed store = submitDiagnostic store (const (pure ()))

submitWith :: PostgreSQL -> (Boundary -> IO ()) -> Request a -> IO (Write a)
submitWith store hook req = fst <$> submitDiagnostic store hook req

submitDiagnostic :: PostgreSQL -> (Boundary -> IO ()) -> Request a -> IO (Write a,Maybe Incident)
submitDiagnostic store barrier req = do
  (answer,report) <- submitMonitored store barrier req
  pure (answer,lastIncident report)

submitReport :: PostgreSQL -> Request a -> IO (Write a,Report)
submitReport store = submitMonitored store (const (pure ()))

submitMonitored :: PostgreSQL -> (Boundary -> IO ()) -> Request a -> IO (Write a,Report)
submitMonitored store barrier req@(Request _ _ _ cmd) = do
  (result,report) <- bounded store once
  let value = case result of
        Right x -> x
        Left bad | proof bad == NoCommit -> Aborted (cause bad)
                 | otherwise -> InDoubt req
  pure (value,report)
  where
    once meter = do
      p <- checked (K.prepare (backendOf store) req)
      mark meter ReadSnapshot
      check <- preflight meter store req p
      case check of
        Left historic -> pure historic
        Right loaded -> do
          mark meter LocalTurn
          withTurn store (K.scopes p) loaded $ \current -> do
            mark meter Admission
            answer <- withCapacity store $ transaction store (write meter p current)
            either throwIO pure answer
    write meter p prepared db = do
      mark meter Protect
      exec db "BEGIN ISOLATION LEVEL READ COMMITTED"
      limitTransaction meter db
      base <- header store db " FOR SHARE"
      ref <- newIORef Nothing
      let facts = access store db True (reserve store db base ref) (guarded store prepared db)
      result <- K.decide facts p >>= checked
      case result of
        K.Conflict -> exec db "ROLLBACK" >> pure BindingConflict
        K.Duplicate value -> exec db "ROLLBACK" >> pure (Replayed value)
        K.CommitNeeded batch -> do
          -- Only a freshly authorized Begin is gated. Historical receipt
          -- recovery and Finish for an earlier exposure stay available.
          case cmd of
            Begin (Grant _ r _ _ _ f _) | Right _ <- K.answer batch,
              Just through <- Map.lookup r (priorFences store), f <= through -> stop Fenced
            _ -> pure ()
          mark meter InstallBatch
          reservation <- readIORef ref >>= maybe (stop Corrupt) pure
          size <- install db (aid store) reservation cmd batch
          barrier BeforeSQLCommit
          commitSQL meter db
          barrier AfterSQLCommit
          forM_ (K.changedRun batch) $ \run -> updateCache store (Cache.committed run size)
          pure (Applied (K.answer batch))

-- A failed optimistic validation releases SQL before any backoff. On
-- unexpected failure the pool discards the connection instead.
transaction :: PostgreSQL -> (Connection -> IO a) -> IO (Either Changed a)
transaction store work = connection (pool store) $ \db -> do
  result <- try (work db)
  case result of
    Left _ -> exec db "ROLLBACK"
    Right _ -> pure ()
  pure result

lose :: PostgreSQL -> Loss -> Request a -> IO (Write a)
lose store point req = submitWith store cut req `catch` \Lost -> pure (InDoubt req)
  where
    cut boundary = case (point,boundary) of
      (BeforeCommit,BeforeSQLCommit) -> throwIO Lost
      (AfterCommit,AfterSQLCommit) -> throwIO Lost
      _ -> pure ()

storage :: PostgreSQL -> Storage IO
storage store = Storage (submitWith store (const (pure ()))) observeQuery (discoverPage store)
  where
    observeQuery :: Query a -> IO (Observation a)
    observeQuery q = case (clockOf store,pointRun q) of
      (Sampled _ _, Just rid) -> orderedRead store q rid
      (_,Just rid) -> attempt $ do
        (tick,load) <- snapshot store $ \db t _ -> (,) t <$> fetchRun store db rid
        run <- load
        K.query (backendOf store) (inputsFor rid run (pure tick)) q >>= checked
      (_,Nothing) -> case q of
        MessageStatus (Envelope _ key _ _) -> attempt $ do
          load <- snapshot store $ \db _ _ -> do
            _ <- keyBytes key
            owner <- messageRun store db key
            case owner of
              Nothing -> pure (pure Nothing)
              Just rid -> do
                resume <- fetchRun store db rid
                pure $ do
                  run <- resume >>= maybe (stop Incomplete) pure
                  Just <$> maybe (stop Incomplete) pure (K.messageOf key run)
          msg <- load
          let messageInputs = (inputsFor (Run 0) Nothing (stop Corrupt))
                { K.messageAt = \k -> if k==key then pure msg else stop Corrupt }
          K.query (backendOf store) messageInputs q >>= checked
        _ -> attempt $ reader store $ \db t _ ->
          K.query (backendOf store) (access store db False (sample store t) (const (stop Corrupt))) q >>= checked
      where
        reader = case q of
          Outcome _ -> evidenceSnapshot
          _ -> snapshot

inputsFor :: Run -> Maybe K.StoredRun -> IO Time -> K.Access IO
inputsFor rid old tick = K.Access
  { K.operationAt = const invalid, K.startAt = const invalid
  , K.resourceTaken = const invalid, K.messageAt = const invalid
  , K.runAt = \r -> if r == rid then pure old else invalid
  , K.allocate = invalid, K.gateTime = tick }
  where
    invalid :: IO b
    invalid = stop Corrupt


-- These cases use K.query's readRun, which folds a time into a run image.
-- Historical receipts and message identities never require the live clock.
pointRun :: Query a -> Maybe Run
pointRun q = case q of
  ByRun r -> Just r
  NextPlan r -> Just r
  NextCheck r _ -> Just r
  NextWork r -> Just r
  Reservable r _ -> Just r
  ReadTurns r _ _ -> Just r
  ReadObligations r _ _ -> Just r
  TimerStatus r _ -> Just r
  Outcome _ -> Nothing
  Locate _ -> Nothing
  Business _ -> Nothing
  MessageStatus _ -> Nothing

-- Copy and verify before locking. A second nonlocking snapshot would miss a
-- writer paused after its gate but before COMMIT. FOR SHARE waits for it.
-- Return immutable inputs and run the pure decision after releasing SQL.
orderedRead :: PostgreSQL -> Query a -> Run -> IO (Observation a)
orderedRead store query rid@(Run n) = do
  (answer,_) <- bounded store $ \meter -> do
    mark meter ReadSnapshot
    load <- snapshot store $ \db _ _ -> fetchRun store db rid
    old <- load
    gate <- case old of
      Nothing -> pure (stop Corrupt)  -- absence belongs to the initial snapshot
      Just run -> do
        mark meter Admission
        result <- withCapacity store $ transaction store $ \db -> do
          mark meter Protect
          exec db "BEGIN ISOLATION LEVEL READ COMMITTED"
          limitTransaction meter db
          base <- header store db " FOR SHARE"
          i <- number n
          traceStep store (Checking rid)
          Only step <- Q.query db "SELECT step FROM run WHERE aid=? AND rid=? FOR SHARE"
            (aid store,i) >>= single
          h <- natural step
          unless (K.runHead run == K.RunHead rid h) (throwIO Changed)
          heads <- directory store db
          latest <- natural (maximum [t | (_,_,_,t) <- heads])
          traceStep store (Sampling rid)
          tick <- sample store (max base latest)
          exec db "COMMIT"
          pure tick
        pure <$> either throwIO pure result
    K.query (backendOf store) (inputsFor rid old gate) query >>= checked
  pure (either (Left . cause) Right answer)

-- One consistent snapshot. Positions establish completeness independently
-- of replay. A receipt without a run is just as durable as an accepted turn.
-- Only verified prefixes feed this index. The final SQL projections are
-- checked separately, never used as evidence about earlier decisions.
data Prior = Prior
  { positions :: !(Map.Map Int (Int64,Int64,Int64))
  , byRun :: !(Map.Map Run K.StoredRun)
  , seenOperations :: !(Set.Set Bytes)
  , starts :: !(Map.Map Bytes (Run,Start))
  , ownersByKey :: !(Map.Map Bytes Run)
  , mailOwners :: !(Map.Map Bytes Run)
  , grantEvents :: !Events
  , prefixBytes :: !(Map.Map Run Integer)
  , lastFitting :: !(Maybe (K.StoredRun,Integer))
  }

-- Preserve a bounded selection after a successful audit. Weight is the
-- serialized input volume, not an estimate of resident Haskell heap.
warmPrefixes :: Cache.Cache -> Prior -> Cache.Cache
warmPrefixes input prior = Cache.finishPriming (foldl' keep budget ranked)
  where
    budget = Cache.validHints (byRun prior) input
    rank (rid,_,w) = (Cache.priority budget rid,Down w)
    complete = [(rid,run,n) | (rid,n) <- Map.toList (prefixBytes prior),
                              Just run <- [Map.lookup rid (byRun prior)]]
    -- With no hint, a whole run retains its original priority over a base.
    ranked = case lastFitting prior of
      Nothing -> sortOn rank complete
      Just (base,w) ->
        let K.RunHead rid _ = K.runHead base
            partial = (rid,base,w)
        in if Cache.priority budget rid<128 && not (Cache.sharesBudget budget) then sortOn rank (partial:complete)
           else sortOn rank complete ++ [partial]
    keep c (_,run,n) = Cache.primed run n c

-- Message identity is immutable, its status is not. Resolve a hit against
-- the currently verified owner so Pending becomes Resolved during replay.
pastFacts :: Prior -> Time -> K.Access IO
pastFacts prior time = K.Access
  { K.operationAt = const (stop Corrupt) -- replayWithSeen requires membership only
  , K.startAt = \k -> pure (Map.lookup (pack k) (starts prior))
  , K.resourceTaken = \k -> pure (Map.member (pack k) (ownersByKey prior))
  , K.messageAt = \k -> case Map.lookup (pack k) (mailOwners prior) of
      Nothing -> pure Nothing
      Just rid -> do
        run <- maybe (stop Corrupt) pure (Map.lookup rid (byRun prior))
        maybe (stop Corrupt) (pure . Just) (K.messageOf k run)
  , K.runAt = \r -> pure (Map.lookup r (byRun prior))
  , K.allocate = stop Corrupt
  , K.gateTime = pure time }

rememberChange :: Cache.Cache -> Prior -> Int -> K.StoredRun -> IO Prior
rememberChange budget prior size run = do
  let v = K.imageOf run
      rid = runId v
      K.RunHead _ stepNo = K.runHead run
      old = Map.lookup rid (byRun prior)
      weight = Map.findWithDefault 0 rid (prefixBytes prior)
      total = weight + toInteger size
      -- Keep at most one base through a cold audit, only on the crossing.
      -- A whole eligible long run has priority when the audit is complete.
      fitting = case old of
        Just prev | Cache.keepsBase budget && not (Cache.crossingFits budget rid stepNo total) && Cache.crossingFits budget rid (stepNo-1) weight ->
          case lastFitting prior of
            Just (earlier,_) | K.RunHead priorId _ <- K.runHead earlier,
              Cache.priority budget priorId < Cache.priority budget rid -> lastFitting prior
            _ -> weight `seq` Just (prev,weight)
        _ -> lastFitting prior
      next = prior { lastFitting = fitting, byRun = Map.insert rid run (byRun prior)
                   , prefixBytes = Map.insert rid total (prefixBytes prior) }
  case old of
    Nothing -> do
      unless (stepNo == 1 && null (mailbox v)) (stop Corrupt)
      let st@(Start key _ _ rs) = binding v
          claim m r = Map.insert (pack r) rid m
      pure next { starts = Map.insert (pack key) (rid,st) (starts prior)
                , ownersByKey = foldl' claim (ownersByKey prior) rs }
    Just prev | lastPosition (K.imageOf prev) == lastPosition v -> pure next
    Just _ -> case K.newestMessage run of
      Just (Envelope r key _ _,Pending (Position _ pos)) -> do
        let k = pack key
        unless (r == rid && pos == lastPosition v && Map.notMember k (mailOwners prior)) (stop Corrupt)
        pure next { mailOwners = Map.insert k rid (mailOwners prior) }
      _ -> stop Corrupt

audit :: PostgreSQL -> Connection -> Time -> [Tip] -> IO (Audit,Cache.Cache)
audit store db t heads = do
  (history,warm) <- auditWith False store db t heads
  verified <- readAudit store db history
  pure (verified,warm)

-- Always check current projections, including when the receipt rows match.
checkProjections :: Bool -> PostgreSQL -> Connection -> [K.StoredRun] -> IO ()
checkProjections legacy store db runs = compareProjections legacy store db runs Nothing

compareProjections :: Bool -> PostgreSQL -> Connection -> [K.StoredRun] -> Maybe Prior -> IO ()
compareProjections legacy store db runs prior = do
  let a = aid store
  checkWork legacy db a runs
  compareDirectory db a [(K.runHead r,K.imageOf r) | r<-runs] prior

compareDirectory :: Connection -> Int64 -> [(K.RunHead,Image)] -> Maybe Prior -> IO ()
compareDirectory db a records prior = do
  let views = map snd records
      bindings = [(i,n,pack k,pack s) | (K.RunHead (Run i) n,v) <- records,
                                          let s@(Start k _ _ _) = binding v]
      owners = [(pack res,i) | v <- views, let Run i = runId v,
                               let Start _ _ _ rs = binding v, res <- rs]
      messages = [(pack key,i) | v <- views, let Run i = runId v,
                                  (Envelope _ key _ _,_) <- mailbox v]
  actualRuns <- Q.query db "SELECT rid,step,business,binding FROM run WHERE aid=?" (Only a)
  live <- mapM (\(i,n,k,s) -> do
    r <- natural i
    h <- natural n
    pure (r,h,k,s)) actualRuns
  unless (sort live == sort bindings) (stop Corrupt)
  -- A replay already has both ordered maps. Compare by exact byte order
  -- without allocating a second copy of the largest SQL projection.
  let ordered getMap fallback = case prior of
        Just verified -> [(k,i) | (k,Run i) <- Map.toAscList (getMap verified)]
        Nothing -> sort fallback
      compareIndex sql expected = do
        _ <- Q.execute db sql (Only a)
        let loop rest = do
              batch <- Q.query_ db "FETCH FORWARD 1024 FROM projection_cursor" :: IO [(Bytes,Int64)]
              let (wanted,later) = splitAt (length batch) rest
              unless (and (zipWith (\(k,i) (b,r) -> k==b && toInteger i==toInteger r) wanted batch)
                      && length wanted == length batch) (stop Corrupt)
              if null batch then unless (null rest) (stop Corrupt) else loop later
        loop expected
        exec db "CLOSE projection_cursor"
  compareIndex "DECLARE projection_cursor NO SCROLL CURSOR FOR SELECT resource,rid FROM owner WHERE aid=? ORDER BY resource"
    (ordered ownersByKey owners)
  compareIndex "DECLARE projection_cursor NO SCROLL CURSOR FOR SELECT message,rid FROM inbox WHERE aid=? ORDER BY message"
    (ordered mailOwners messages)

-- One server cursor, one transaction and one snapshot. Neither OFFSET nor
-- independent page snapshots can preserve the authority-wide order.
foldHistory :: PostgreSQL -> Connection -> a -> (a -> Entry -> IO a) -> IO a
foldHistory store db initialState reduce = do
  _ <- Q.execute db
    "DECLARE receipt_cursor NO SCROLL CURSOR FOR SELECT lane,pos,height,tick,op,rid,step,body FROM receipt WHERE aid=? ORDER BY tick,height,lane,pos"
    (Only (aid store))
  let loop acc = do
        page <- Q.query_ db "FETCH FORWARD 512 FROM receipt_cursor"
        if null page then pure acc else do
          next <- foldM reduce acc page
          next `seq` loop next
  result <- loop initialState
  exec db "CLOSE receipt_cursor"
  pure result

-- Legacy points contain the actual prefix, and still need full rows.
-- Modern cuts need only the lane tips and the first row after each cut.
streamingAudit :: Cache.Cache -> PostgreSQL -> Connection -> Time -> [Tip] -> IO (Replay,Cache.Cache)
streamingAudit = streamWith False

streamWith :: Bool -> Cache.Cache -> PostgreSQL -> Connection -> Time -> [Tip] -> IO (Replay,Cache.Cache)
streamWith charged budget store db t heads = do
  Only count <- Q.query db "SELECT legacy_count FROM lineage WHERE aid=?" (Only (aid store)) >>= single
  if (count::Int64) /= 0 then scanWith charged True False budget Set.empty store db t heads else do
    links <- readLinks db (aid store)
    cuts <- mapM (\(_,_,_,b) -> checked (parse (Manifest b))) links
    let points = Set.fromList [(l,i) | cut <- cuts, ((l,p,_,_),_) <- lanes cut,
                                i <- p:[p+1 | p<maxBound]]
    scanWith charged False False budget points store db t heads

auditWith :: Bool -> PostgreSQL -> Connection -> Time -> [Tip]
          -> IO (Replay,Cache.Cache)
auditWith legacy = scanAudit True legacy Cache.empty Set.empty

scanAudit :: Bool -> Bool -> Cache.Cache -> Set.Set (Int,Int64) -> PostgreSQL -> Connection -> Time -> [Tip]
          -> IO (Replay,Cache.Cache)
scanAudit = scanWith False

auditWeight :: PostgreSQL -> Connection -> [Tip] -> IO Integer
auditWeight store db heads = do
  Only bytes <- Q.query db "SELECT coalesce(sum(octet_length(body)+octet_length(op)),0) FROM receipt WHERE aid=?" (Only (aid store)) >>= single
  pure (max (sum [toInteger p | (_,p,_,_) <- heads]*12288) (bytes*24))

-- Precharged callers hold their reservation across verification and all
-- later uses of the replay value. Ordinary audits take their own charge.
cacheSelection :: Cache.Cache -> PostgreSQL -> Connection -> IO Cache.Cache
cacheSelection budget store db = if Cache.sharesBudget budget then do
      weights <- Q.query db
        "SELECT rid,sum(octet_length(body))::bigint,greatest(count(*)*320,sum(octet_length(body)))::bigint FROM receipt WHERE aid=? AND rid IS NOT NULL GROUP BY rid"
        (Only (aid store)) :: IO [(Int64,Integer,Integer)]
      sizes <- mapM (\(i,b,w) -> do r <- Run <$> natural i; pure (r,b,w)) weights
      let small = sum (take 128 (sort [w | (_,_,w)<-sizes,w<=Cache.smallLimit budget]))
      pure (Cache.allocateResidual sizes (Cache.leaveRoom small budget))
      else pure budget

scanWith :: Bool -> Bool -> Bool -> Cache.Cache -> Set.Set (Int,Int64) -> PostgreSQL -> Connection -> Time -> [Tip]
         -> IO (Replay,Cache.Cache)
scanWith charged fullRows legacy budget points store db t heads = do
  let K.Backend owner era _ = backendOf store
      empty = Map.fromList [(lane,(0,0,0)) | (lane,_,_,_) <- heads]
      initialState = Prior empty Map.empty Set.empty Map.empty Map.empty Map.empty [] Map.empty Nothing
      scope rows = (owner,era,incarnation store,clockName (clockOf store),t,heads,rows)
      startIndex = indexOf (scope [])
      add selection (prior,ix,acc) row@(lane,p,h,at,_,_,_,_) = do
        next <- step selection prior row
        let retain = if fullRows then row:acc else []
        -- Full legacy and retained histories can use the lazy complete
        -- index. For cold service keep one rolling tip per lane and cuts.
        updated <- if fullRows || Set.null points then pure ix else do
          (_,previous) <- maybe (stop Incomplete) pure (Map.lookup (lane,p-1) ix)
          let value = digest (previous,row)
              old = if Set.member (lane,p-1) points then ix else Map.delete (lane,p-1) ix
          value `seq` pure (Map.insert (lane,p) ((lane,p,h,at),value) old)
        updated `seq` retain `seq` pure (next,updated,retain)
  let enter action | charged = action
                   | otherwise = do
                       weight <- auditWeight store db heads
                       Replay.withBytes weight (stop Contended) action
  enter $ do
    selection <- cacheSelection budget store db
    (history,ix,backwards) <- foldHistory store db (initialState,startIndex,[]) (add selection)
    let tips = positions history
        runs = Map.elems (byRun history)
        full = scope (reverse backwards)
    unless (heads == [(i,p,h,time) | (i,(p,h,time)) <- Map.toAscList tips]) (stop Incomplete)
    compareProjections legacy store db runs (Just history)
    let warm = warmPrefixes selection history
        actual = if fullRows then indexOf full else ix
    warm `seq` pure (Replay full (reverse (grantEvents history)) runs actual,warm)
  where
    step selection prior (lane,pos,height,tick,op,rid,h,bytes) = do
      let tips = positions prior
      (priorPos,priorHeight,priorTime) <- maybe (stop Incomplete) pure (Map.lookup lane tips)
      unless (pos == priorPos+1 && height > priorHeight && tick >= priorTime) (stop Incomplete)
      row <- checked (K.decodeRecord bytes)
      time <- natural tick
      unless (op == pack (K.recordId row) && time == K.recordTime row && time <= t) (stop Corrupt)
      pointer <- case (rid,h) of
        (Nothing,Nothing) -> pure Nothing
        (Just i,Just j) -> Just <$> (K.RunHead <$> (Run <$> natural i) <*> natural j)
        _ -> stop Corrupt
      unless (pointer == K.recordHead row) (stop Corrupt)
      let seen k = pure (Set.member (pack k) (seenOperations prior))
      change <- K.replayWithSeen seen (backendOf store) (pastFacts prior time) row >>= checked
      updated <- maybe (pure prior) (rememberChange selection prior (BS.length bytes)) change
      event <- checked (grantEvent row)
      let events = case event of
            Nothing -> grantEvents prior
            Just fact -> (lane,pos,fact) : grantEvents prior
      pure $! updated { grantEvents = events, positions = Map.insert lane (pos,height,tick) tips
                      , seenOperations = Set.insert op (seenOperations prior) }

-- Retain the original provisioning receipt. Both versions may coexist on
-- separate authorities, but a handle accepts exactly one projection version.
allowWorkV2 :: Connection -> IO ()
allowWorkV2 db = exec db
  "ALTER TABLE authority DROP CONSTRAINT authority_version_check, ADD CONSTRAINT authority_version_check CHECK(version IN (1,2,3))"

migrateWork :: Bytes -> K.Backend -> Clock -> IO (Either AdminFailure ())
migrateWork = migrateWorkWith (const (pure ()))

migrateWorkWith :: (Boundary -> IO ()) -> Bytes -> K.Backend -> Clock -> IO (Either AdminFailure ())
migrateWorkWith barrier dsn backend@(K.Backend owner _ _) clock = administer $ \meter ->
  withAudit $ bracket (newPool dsn) closePool $ \p -> connection p $ \db -> do
    mark meter Protect
    exec db "BEGIN ISOLATION LEVEL READ COMMITTED"
    exec db "LOCK TABLE authority,work,schedule IN ACCESS EXCLUSIVE MODE"
    (i,uid,k,serving,v) <- Q.query db
      "SELECT aid,incarnation::text,lane_count,mode='serving',version FROM authority WHERE identity_bytes=?"
      (Only (blob owner)) >>= single
    unless (v == 1 || v == 2 || v == 3) (stop Incompatible)
    store <- make p backend clock i uid k
    base <- headerVersion v serving store db ""
    heads <- directory store db
    latest <- natural (maximum [t | (_,_,_,t) <- heads])
    case clock of
      Manual -> when (base < latest) (stop ClockRegression)
      Sampled _ _ -> pure ()
    (history@(Replay _ _ runs _),_) <- auditWith (v==1) store db (max base latest) heads
    when (v==3) $ do
      _ <- readAudit store db history
      pure ()
    when (v==1) $ do
      mark meter InstallBatch
      allowWorkV2 db
      -- Only these projection guards prevent an in-place, same-step
      -- rewrite. Exclusion and transactional DDL cover the whole rebuild.
      exec db "ALTER TABLE work DISABLE TRIGGER advance_work"
      exec db "ALTER TABLE schedule DISABLE TRIGGER retire"
      mapM_ (installWork db i) runs
      exec db "SET CONSTRAINTS ALL IMMEDIATE"
      exec db "ALTER TABLE schedule ENABLE TRIGGER retire"
      exec db "ALTER TABLE work ENABLE TRIGGER advance_work"
      checkWork False db i runs
      one $ Q.execute db "UPDATE authority SET version=2 WHERE aid=? AND version=1" (Only i)
      _ <- headerVersion 2 serving store db ""
      barrier BeforeSQLCommit
    commitSQL meter db
    when (v==1) (barrier AfterSQLCommit)
