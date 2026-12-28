{-# LANGUAGE GeneralizedNewtypeDeriving, GADTs, OverloadedStrings, RankNTypes, ScopedTypeVariables #-}
module Synaphe.Storage.SQLite.Internal where

import Control.Exception
import Data.Binary (Binary)
import Control.Monad (foldM, forM_, unless, when)
import Data.Functor.Identity (runIdentity)
import Data.IORef
import Data.Int (Int64)
import Data.List (find, sort)
import qualified Data.Map.Strict as Map
import qualified Database.SQLite.Simple as Q
import Database.SQLite.Simple (Connection, Only(..))
import Synaphe (Time)
import Synaphe.Storage
import qualified Synaphe.Storage.Backend as K
import Synaphe.Storage.Conformance (Loss(..))
import Synaphe.Storage.SQLite.SQL
import Synaphe.Storage.SQLite.Work

data Boundary = BeforeSQLCommit | AfterSQLCommit deriving (Eq,Show)
data Lost = Lost deriving Show
instance Exception Lost
data Changed = Changed deriving Show
instance Exception Changed

initialize :: FilePath -> K.Backend -> Clock -> IO (Either Failure SQLite)
initialize path backend@(K.Backend a e _) clock = attempt $ do
  store <- newHandle path backend clock
  budget <- newIORef (retries store)
  connection store True budget $ \db -> do
    waitLock budget (Q.execute_ db "BEGIN IMMEDIATE")
    Only (n :: Int) <- Q.query_ db
      "SELECT (SELECT count(*) FROM main.sqlite_schema)+(SELECT count(*) FROM continuity.sqlite_schema)" >>= single
    unless (n == 0) (stop Incompatible)
    mapM_ (Q.execute_ db) schema
    Q.execute db "INSERT INTO metadata VALUES(1,?,?,?,0,0)" (pack a,pack e,clockName clock)
    Only (ddl :: Int64) <- Q.query_ db "PRAGMA main.schema_version" >>= single
    Q.execute db "INSERT INTO continuity.witness SELECT 1,instance,stamp,?,? FROM main.marker"
      (pack (pathOf store),ddl)
    (_,_,uid) <- header store db
    waitLock budget (Q.execute_ db "COMMIT")
    pure store { incarnation = uid }

-- | Operator evidence for a known restore. Capture on a quiesced,
-- trusted source and retain independently of both SQLite files.
newtype ResumePoint = ResumePoint (Bytes,Bytes) deriving (Eq,Binary)

pointAt :: Connection -> IO ResumePoint
pointAt db = ResumePoint <$> (Q.query_ db
  "SELECT instance,stamp FROM continuity.witness WHERE id=1" >>= single)

resumePoint :: SQLite -> IO (Either Failure ResumePoint)
resumePoint store = attempt $ do
  budget <- newIORef (retries store)
  snapshot store budget $ \db _ _ _ -> pointAt db

-- | Routine process restart only, with the original pair intact.
reopen :: FilePath -> K.Backend -> Clock -> IO (Either Failure SQLite)
reopen path backend clock = openChecked path backend clock Nothing

-- | Known restore requires an independently retained exact point.
-- An old or missing point never authorizes service of a replacement.
reopenRestored :: FilePath -> K.Backend -> Clock -> Maybe ResumePoint -> IO (Either Failure SQLite)
reopenRestored _ _ _ Nothing = pure (Left Incomplete)
reopenRestored path backend clock point = openChecked path backend clock point

openChecked :: FilePath -> K.Backend -> Clock -> Maybe ResumePoint -> IO (Either Failure SQLite)
openChecked path backend clock expected = attempt $ do
  store <- newHandle path backend clock
  budget <- newIORef (retries store)
  snapshot store budget $ \db t total uid -> do
    forM_ expected $ \required -> do
      actual <- pointAt db
      unless (required == actual) (stop Incomplete)
    _ <- audit False db backend t total
    pure store { incarnation = uid }

advanceTo :: SQLite -> Time -> IO (Either Failure ())
advanceTo store t = attempt $ do
  case clockOf store of
    Sampled _ _ -> stop Incompatible
    Manual -> pure ()
  budget <- newIORef (retries store)
  connection store False budget $ \db -> do
    waitLock budget (Q.execute_ db "BEGIN IMMEDIATE")
    (old,_,_) <- header store db
    when (t < old) (stop ClockRegression)
    new <- number t
    Q.execute db "UPDATE metadata SET tick=? WHERE id=1" (Only new)
    seal db
    waitLock budget (Q.execute_ db "COMMIT")

-- This is a disposable, handle-local cache. An older reader may finish
-- after a newer writer. Never let it displace a later prefix.
remember :: SQLite -> K.StoredRun -> IO ()
remember store run = atomicModifyIORef' (cache store) $ \m ->
  let K.RunHead rid n = K.runHead run
      keep old = let K.RunHead _ k = K.runHead old in if k > n then old else run
      room | Map.size m >= 128 && Map.notMember rid m = Map.deleteMin m
           | otherwise = m
  in (Map.alter (Just . maybe run keep) rid room,())

-- Materialize strict byte rows in the reader. The returned action owns
-- no statement or connection and runs only after the submit reader closes.
fetchRun :: SQLite -> Connection -> Run -> IO (IO (Maybe K.StoredRun))
fetchRun store db rid@(Run n) = do
  i <- number n
  found <- Q.query db "SELECT head,business,binding FROM runs WHERE rid=?" (Only i) >>= optional
  case found of
    Nothing -> pure (pure Nothing)
    Just (headNo,key,body) -> do
      h <- natural headNo
      cached <- Map.lookup rid <$> readIORef (cache store)
      let (after,base) = case cached of
            Just old | K.RunHead _ k <- K.runHead old, k <= h -> (k,Just old)
            _ -> (0,Nothing)
          expected = K.RunHead rid h
          backend = backendOf store
      previous <- number after
      rows <- if h == after then pure [] else Q.query db
        "SELECT op,step,body FROM operations WHERE rid=? AND step>? ORDER BY step" (i,previous)
      pure $ do
        traceStep store (maybe Rebuild (const Extend) base rid (length rows))
        records <- mapM (\(op,step,payload) -> do
          row <- checked (K.decodeRecord payload)
          pos <- natural step
          unless (pack (K.recordId row) == op && K.recordHead row == Just (K.RunHead rid pos)) (stop Corrupt)
          pure row) rows
        run <- checked $ case base of
          Nothing -> K.restoreRun backend expected records
          Just old -> K.extendRun backend old expected records
        let s@(Start k _ _ _) = binding (K.imageOf run)
        unless (body == pack s && key == pack k) (stop Corrupt)
        remember store run
        pure (Just run)

-- The sole run reader available inside the writer. It can check a prepared
-- head or force a fresh preflight. There is no replay fallback here.
guarded :: Maybe K.StoredRun -> Connection -> Run -> IO (Maybe K.StoredRun)
guarded prepared db rid@(Run n) = do
  i <- number n
  actual <- Q.query db "SELECT head FROM runs WHERE rid=?" (Only i) >>= optional
  case (actual,prepared) of
    (Nothing,Nothing) -> pure Nothing
    (Just (Only h),Just run) -> do
      j <- natural h
      unless (K.runHead run == K.RunHead rid j) (throwIO Changed)
      pure (Just run)
    _ -> throwIO Changed

messageRun :: Connection -> Message -> IO (Maybe Run)
messageRun db k = do
  row <- Q.query db "SELECT rid FROM messages WHERE message=?" (Only (pack k)) >>= optional
  traverse (\(Only i) -> Run <$> natural i) row

access :: SQLite -> Connection -> Time -> (Run -> IO (Maybe K.StoredRun)) -> K.Access IO
access store db t load = K.Access
  { K.operationAt = \k -> do
      row <- Q.query db "SELECT body FROM operations WHERE op=?" (Only (pack k)) >>= optional
      traverse (checked . K.decodeRecord . fromOnly) row
  , K.startAt = \k -> do
      old <- Q.query db "SELECT rid,binding FROM runs WHERE business=?" (Only (pack k)) >>= optional
      traverse (\(i,bytes) -> (,) <$> (Run <$> natural i) <*> unpack bytes) old
  , K.resourceTaken = \k -> do
      Only (n :: Int) <- Q.query db "SELECT count(*) FROM owners WHERE resource=?" (Only (pack k)) >>= single
      pure (n == 1)
  , K.messageAt = \k -> do
      row <- messageRun db k
      traverse (\rid -> do
        run <- load rid >>= maybe (stop Corrupt) pure
        single [pair | pair@(Envelope _ key _ _,_) <- mailbox (K.imageOf run), k == key]) row
  , K.runAt = load
  , K.allocate = do
      Only lastId <- Q.query_ db "SELECT coalesce(max(rid),0) FROM runs" >>= single
      when (lastId == maxBound) (stop Exhausted)
      Run <$> natural (lastId+1)
  , K.gateTime = sample store t
  }

preflight :: SQLite -> Budget -> Request a -> K.Prepared a
          -> IO (Either (Write a) (Maybe K.StoredRun))
preflight store budget req p = do
  resume <- snapshot store budget $ \db t _ _ -> do
    historical <- K.query (backendOf store) (access store db t (const (stop Corrupt))) (Outcome req) >>= checked
    case historical of
      Found value -> pure (pure (Left (Replayed value)))
      DifferentBinding -> pure (pure (Left BindingConflict))
      Retired -> stop Incomplete
      NotObserved -> do
        action <- case K.scopes p of
          K.Starting _ _ -> pure (pure Nothing)
          K.OnRun rid -> fetchRun store db rid
          K.Admitting k rid -> messageRun db k >>= fetchRun store db . maybe rid id
        pure (Right <$> action)
  resume

-- The canonical operation is the durable fact. Only new identities need
-- index writes. Dispositions and leases are reconstructed from the run prefix.
install :: Connection -> Int64 -> Command a -> K.Batch a -> IO ()
install db count cmd batch = do
  when (count == maxBound) (stop Exhausted)
  let row = K.record batch
  (rid,step) <- case K.changedRun batch of
    Nothing -> pure (Nothing,Nothing)
    Just run -> do
      let K.RunHead (Run i) j = K.runHead run
          start@(Start k _ _ rs) = binding (K.imageOf run)
      r <- number i
      h <- number j
      if h == 1 then do
          Q.execute db "INSERT INTO runs VALUES(?,?,?,?)" (r,h,pack k,pack start)
          forM_ rs $ \res -> Q.execute db "INSERT INTO owners VALUES(?,?)" (pack res,r)
        else do
          Q.execute db "UPDATE runs SET head=? WHERE rid=? AND head=?" (h,r,h-1)
          changed <- Q.changes db
          unless (changed == 1) (stop Corrupt)
      case cmd of
        Admit (Envelope _ key _ _) | Inserted _ <- K.answer batch ->
          Q.execute db "INSERT INTO messages VALUES(?,?)" (pack key,r)
        _ -> pure ()
      installWork db run
      pure (Just r,Just h)
  Q.execute db "INSERT INTO operations VALUES(?,?,?,?,?)"
    (count+1,pack (K.recordId row),rid,step,K.encodeRecord row)
  t <- number (K.recordTime row)
  Q.execute db "UPDATE metadata SET tick=?,total=? WHERE id=1" (t,count+1)

  seal db

-- Only a failed COMMIT with proven rollback can move back from
-- Unresolved to RolledBack. Never rerun a possibly committed body.
submitDetailed :: SQLite -> Request a -> IO (Write a, Maybe Incident)
submitDetailed store = submitDiagnostic store (const (pure ()))

submitWith :: SQLite -> (Boundary -> IO ()) -> Request a -> IO (Write a)
submitWith store hook req = fst <$> submitDiagnostic store hook req

submitDiagnostic :: SQLite -> (Boundary -> IO ()) -> Request a -> IO (Write a,Maybe Incident)
submitDiagnostic store barrier req@(Request _ _ _ cmd) = do
  budget <- newIORef (retries store)
  stage <- newIORef Prepare
  certainty <- newIORef NoWrite
  secondary <- newIORef Nothing
  let backend = backendOf store
      mark = writeIORef stage
      abort :: Connection -> Cause -> IO (Either Cause b)
      abort db why = do
        rolled <- capture (traceStep store RollingBack >> Q.execute_ db "ROLLBACK")
        case rolled of
          Right () -> writeIORef certainty RolledBack
          Left err -> writeIORef secondary (Just err)
        pure (Left why)
      commit db = do
        mark Commit
        writeIORef certainty Unresolved
        let once = Q.execute_ db "COMMIT" `catch` \err -> do
              when (Q.sqlError err == Q.ErrorBusy) (traceStep store CommitBlocked)
              throwIO err
        result <- capture (waitLock budget once)
        case result of
          Left why@(Cause Contended _) -> abort db why
          Left why -> pure (Left why)
          Right () -> do
            writeIORef certainty Committed
            mark Acknowledge
            barrier AfterSQLCommit
            pure (Right ())
      write db p prepared = do
        mark AcquireWriter
        waitLock budget (Q.execute_ db "BEGIN IMMEDIATE")
        mark ReadFacts
        traceStep store Gate
        verdict <- capture $ do
          (t,count,_) <- header store db
          result <- K.decide (access store db t (guarded prepared db)) p >>= checked
          case result of
            K.CommitNeeded batch -> do
              mark InstallBatch
              beforeInstall store db
              install db count cmd batch
              barrier BeforeSQLCommit
            _ -> pure ()
          pure result
        case verdict of
          Left why -> abort db why
          Right K.Conflict -> Q.execute_ db "ROLLBACK" >> pure (Right BindingConflict)
          Right (K.Duplicate value) -> Q.execute_ db "ROLLBACK" >> pure (Right (Replayed value))
          Right (K.CommitNeeded batch) -> do
            committed <- commit db
            case committed of
              Left why -> pure (Left why)
              Right () -> do
                forM_ (K.changedRun batch) (remember store)
                mark Close
                pure (Right (Applied (K.answer batch)))
      loop p left = do
        mark ReadSnapshot
        check <- preflight store budget req p
        case check of
          Left historic -> pure (Right historic)
          Right loaded -> connection store False budget (\db -> write db p loaded)
            `catch` \Changed -> do
              -- No SQL mutation has run. The old writer has closed.
              traceStep store RetryHead
              if left <= 0 then stop Contended else loop p (left-1)
  result <- capture (checked (K.prepare backend req) >>= \p -> loop p (32::Int))
  case either Left id result of
    Right value -> pure (value,Nothing)
    Left why@(Cause f _) -> do
      evidence <- readIORef certainty
      failurePhase <- readIORef stage
      other <- readIORef secondary
      let incident = Incident failurePhase why evidence other (recommend evidence f)
          answer = case evidence of
            NoWrite -> Aborted f
            RolledBack -> Aborted f
            _ -> InDoubt req
      pure (answer,Just incident)

lose :: SQLite -> Loss -> Request a -> IO (Write a)
lose store point req = submitWith store cut req `catch` \Lost -> pure (InDoubt req)
  where
    cut boundary = case (point,boundary) of
      (BeforeCommit,BeforeSQLCommit) -> throwIO Lost
      (AfterCommit,AfterSQLCommit) -> throwIO Lost
      _ -> pure ()

storage :: SQLite -> Storage IO
storage store = Storage (submitWith store (const (pure ()))) observeQuery (discoverPage store)
  where
    observeQuery :: Query a -> IO (Observation a)
    observeQuery q = attempt $ do
      budget <- newIORef (retries store)
      snapshot store budget $ \db t _ _ -> do
        let load rid = fetchRun store db rid >>= id
        K.query (backendOf store) (access store db t load) q >>= checked


-- Full audit on cold open. Verify the authority log in commit order, then
-- compare every materialized binding with independently replayed decisions.
audit :: Bool -> Connection -> K.Backend -> Time -> Int64 -> IO [K.StoredRun]
audit legacy db backend t total = do
  forM_ ["PRAGMA main.integrity_check","PRAGMA continuity.integrity_check"] $ \sql -> do
    integrity <- Q.query_ db sql
    unless (integrity == [Only ("ok" :: String)]) (stop Corrupt)
  Only (violations :: Int) <- Q.query_ db "SELECT count(*) FROM pragma_foreign_key_check" >>= single
  unless (violations == 0) (stop Corrupt)
  rows <- Q.query_ db "SELECT pos,op,rid,step,body FROM operations ORDER BY pos"
  unless (fromIntegral (length rows) == total) (stop Corrupt)
  (_,byId,_,_) <- foldM step (1,Map.empty,Map.empty,0) rows
  let runs = Map.elems byId
  checkWork legacy db runs
  let views = map K.imageOf runs
      bindings = [(i,n,pack k,pack s) | r <- runs, let K.RunHead (Run i) n = K.runHead r,
                                          let s@(Start k _ _ _) = binding (K.imageOf r)]
      owners = [(pack res,i) | v <- views, let Run i = runId v,
                               let Start _ _ _ rs = binding v, res <- rs]
      messages = [(pack key,i) | v <- views, let Run i = runId v,
                                  (Envelope _ key _ _,_) <- mailbox v]
  actualRuns <- Q.query_ db "SELECT rid,head,business,binding FROM runs"
  heads <- mapM (\(i,n,k,s) -> do
    r <- natural i
    h <- natural n
    pure (r,h,k,s)) actualRuns
  actualOwners <- index "SELECT resource,rid FROM owners"
  actualMail <- index "SELECT message,rid FROM messages"
  unless (sort heads == sort bindings && sort owners == sort actualOwners &&
          sort messages == sort actualMail) (stop Corrupt)
  pure runs
  where
    index sql = do
      rows <- Q.query_ db sql
      mapM (\(k,i) -> do rid <- natural i; pure (k,rid)) rows
    step (expected,runs,records,lastTime) (pos,op,rid,h,bytes) = do
      row <- checked (K.decodeRecord bytes)
      unless (pos == (expected :: Int64) && op == pack (K.recordId row) &&
              lastTime <= K.recordTime row && K.recordTime row <= t) (stop Corrupt)
      pointer <- case (rid,h) of
        (Nothing,Nothing) -> pure Nothing
        (Just i,Just j) -> Just <$> (K.RunHead <$> (Run <$> natural i) <*> natural j)
        _ -> stop Corrupt
      unless (pointer == K.recordHead row) (stop Corrupt)
      let views = map K.imageOf (Map.elems runs)
          prior = K.Access
            { K.operationAt = \k -> pure (Map.lookup (pack k) records)
            , K.startAt = \k -> pure $ find (\(_,Start other _ _ _) -> k == other)
                                    [(runId v,binding v) | v <- views]
            , K.resourceTaken = \k -> pure $ any (\v -> case binding v of
                  Start _ _ _ rs -> k `elem` rs) views
            , K.messageAt = \k -> pure $ find (\(Envelope _ key _ _,_) -> k == key)
                                           (concatMap mailbox views)
            , K.runAt = \r -> pure (Map.lookup r runs)
            , K.allocate = pure (Run 0)
            , K.gateTime = pure lastTime }
      change <- checked (runIdentity (K.replay backend prior row))
      let updated = case change of
            Nothing -> runs
            Just run -> Map.insert (runId (K.imageOf run)) run runs
      pure (expected+1,updated,Map.insert op row records,K.recordTime row)

-- Explicit, idempotent maintenance. The old pair must verify before the
-- first projection write. Both format markers and the seal commit together.
migrateWork :: FilePath -> K.Backend -> Clock -> IO (Either Failure ())
migrateWork = migrateWorkWith (const (pure ()))

migrateWorkWith :: (Boundary -> IO ()) -> FilePath -> K.Backend -> Clock -> IO (Either Failure ())
migrateWorkWith barrier path backend clock = attempt $ do
  store <- newHandle path backend clock
  budget <- newIORef (retries store)
  connection store False budget $ \db -> do
    waitLock budget (Q.execute_ db "BEGIN IMMEDIATE")
    Only v <- Q.query_ db "PRAGMA main.user_version" >>= single
    unless (v == 2 || v == 3) (stop Incompatible)
    (t,total,_) <- headerVersion v store db
    runs <- audit (v == 2) db backend t total
    when (v == 2) $ do
      mapM_ (installWork db) runs
      checkWork False db runs
      Q.execute_ db "PRAGMA main.user_version=3"
      Q.execute_ db "PRAGMA continuity.user_version=3"
      Q.execute_ db "UPDATE marker SET stamp=randomblob(16) WHERE id=1"
      seal db
      _ <- header store db
      barrier BeforeSQLCommit
    waitLock budget (Q.execute_ db "COMMIT")
    when (v == 2) (barrier AfterSQLCommit)
