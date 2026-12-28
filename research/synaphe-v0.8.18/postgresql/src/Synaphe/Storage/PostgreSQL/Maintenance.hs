{-# LANGUAGE OverloadedStrings #-}
-- | Trusted, externally isolated maintenance only. Never activate two
-- restored copies. Neither local replay nor a local receipt can fence an
-- independent primary, prove backup freshness or recall an external send.
module Synaphe.Storage.PostgreSQL.Maintenance where

import Control.Exception (bracket,mask,mask_,finally,onException)
import Control.Monad (unless,when)
import Synaphe.Storage.PostgreSQL.Lineage
import qualified Data.ByteString as BS
import Data.Int (Int64)
import Data.IORef (IORef,newIORef,atomicModifyIORef',mkWeakIORef,readIORef,writeIORef)
import qualified Synaphe.Storage.PostgreSQL.Replay as Admission
import qualified Synaphe.Storage.PostgreSQL.Cache as Cache
import Data.List (find)
import qualified Database.PostgreSQL.Simple as Q
import Database.PostgreSQL.Simple (Connection,Only(..))
import Paths_synaphe_postgresql (getDataFileName)
import Synaphe (Time)
import Synaphe.Storage hiding (status)
import qualified Synaphe.Storage.Backend as K
import Synaphe.Storage.PostgreSQL.Internal
import Synaphe.Storage.PostgreSQL.SQL
import Synaphe.Storage.PostgreSQL.Policy

data ServingLifetime = Lifetime Bytes Manifest ActivationId deriving Eq
instance Show ServingLifetime where
  show (Lifetime uid _ key) = "Lifetime " ++ show uid ++ " " ++ show key
data ActivationStatus = NotSeen | Active ServingLifetime | Replaced ServingLifetime
  deriving (Eq,Show)
-- Non-authorizing observation in one snapshot. Left means unresolved.
data ActivationEvidence = CurrentServing | CurrentOffline | ActivationSuperseded | NotRecorded
  deriving (Eq,Show)

-- No serving operations, instance for serialization, or public constructor.
data VerifiedRestore = VerifiedRestore Bytes K.Backend Clock Deployment Manifest !Retained
data PreparedStop = PreparedStop PostgreSQL Manifest !Retained

-- Reuse is optional. Only the winning consumer owns the reservation.
-- Dropping an unconsumed plan also returns its charge when collected.
type Retained = Maybe (IORef (Maybe (Replay,IORef Bool,IO ())))

withRetained :: Retained -> (Maybe Replay -> IO a) -> IO a
withRetained Nothing use = use Nothing
withRetained (Just ref) use = mask $ \restore -> do
  item <- atomicModifyIORef' ref (\current -> (Nothing,current))
  case item of
    Nothing -> restore (use Nothing)
    Just (replay,claimed,release) -> do
      writeIORef claimed True
      restore (use (Just replay)) `finally` release

retain :: Maybe Integer -> Replay -> IO Retained
retain allowance r@(Replay (_,_,_,_,_,_,rows) _ _ _) = mask_ $ do
  let count = toInteger (length rows)
      bytes = foldl' (\n (_,_,_,_,op,_,_,body) -> n + toInteger (BS.length op) + toInteger (BS.length body)) 0 rows
      charge = max 65536 (max (count*6144) (bytes*12))
      eligible = case allowance of
        Nothing -> count<=16384 && bytes<=16*1024*1024
        Just cap -> charge<=cap
  lease <- if eligible then Admission.reserveBytes charge else pure Nothing
  case lease of
    Nothing -> pure Nothing
    Just release -> (do
      claimed <- newIORef False
      ref <- newIORef (Just (r,claimed,release))
      _ <- mkWeakIORef ref (readIORef claimed >>= \won -> unless won release)
      pure (Just ref)) `onException` release

-- A separate migration keeps the original schema receipt byte-compatible.
installHandover :: Bytes -> IO (Either AdminFailure ())
installHandover dsn = administer $ \meter -> bracket (connect dsn) Q.close $ \c -> do
  mark meter InstallBatch
  exec c "BEGIN"
  installActivationTable c
  commitSQL meter c

checkHandover :: Bytes -> IO (Either Failure ())
checkHandover dsn = attempt $ bracket (connect dsn) Q.close checkInstall

checkInstall :: Connection -> IO ()
checkInstall db = do
  ddl <- getDataFileName "handover.sql" >>= readFile
  Only bytes <- Q.query_ db "SELECT ddl FROM handover_install WHERE singleton" >>= single
  unless (pack ddl == bytes) (stop SchemaMismatch)
  [Only True] <- Q.query_ db "SELECT NOT EXISTS(SELECT aid,request_bytes,source_uid,target_uid,required_point FROM activation WHERE false)"
  pure ()

-- All conforming commits first hold FOR SHARE on their own authority.
-- Hold FOR UPDATE on the target throughout inspection. Drain sibling
-- allocators only for the final capacity check through COMMIT. Concurrent
-- administrative transitions serialize BEFORE either takes a row lock.
-- SHARE UPDATE EXCLUSIVE conflicts with itself, but is compatible with
-- the ROW SHARE / ROW EXCLUSIVE table locks of ordinary writers.
beginTransition :: Connection -> IO ()
beginTransition c = do
  exec c "BEGIN ISOLATION LEVEL READ COMMITTED"
  exec c "LOCK TABLE authority IN SHARE UPDATE EXCLUSIVE MODE"

finishAllocator :: Connection -> IO ()
finishAllocator c = do
  exec c "LOCK TABLE authority IN EXCLUSIVE MODE"
  checkAllocator c

-- Legacy adoption also performs DDL and retains the original exclusion.
protectAll :: Connection -> IO ()
protectAll c = do
  exec c "BEGIN ISOLATION LEVEL READ COMMITTED"
  exec c "LOCK TABLE authority IN EXCLUSIVE MODE"

protected :: Bytes -> K.Backend -> Clock -> (PostgreSQL -> Connection -> Bool -> IO a) -> IO a
protected dsn backend@(K.Backend a _ _) clock action =
  withAudit $ bracket (newPool dsn) closePool $ \p -> connection p $ \c -> do
    beginTransition c
    (i,uid,k,serving) <- Q.query c
      "SELECT aid,incarnation::text,lane_count,mode='serving' FROM authority WHERE identity_bytes=? FOR UPDATE"
      (Only (blob a)) >>= single
    db <- make p backend clock i uid k
    _ <- headerFor serving db c ""
    checkInstall c
    action db c serving

inspectHistory :: PostgreSQL -> Connection -> Bool -> Int -> Maybe Replay -> IO Replay
inspectHistory db c serving version cached = do
  base <- headerVersion version serving db c ""
  heads <- directory db c
  latest <- natural (maximum [t | (_,_,_,t) <- heads])
  case clockOf db of
    Manual -> when (base < latest) (stop ClockRegression)
    Sampled _ _ -> pure ()
  let t = max base latest
  case cached of
    Nothing -> fst <$> auditWith False db c t heads
    Just replay@(Replay expected _ runs _) -> do
      let K.Backend a e _ = backendOf db
          (a0,e0,uid,domain,at,tips,rows) = expected
      unless ((a,e,incarnation db,clockName (clockOf db),t,heads)==(a0,e0,uid,domain,at,tips)) (stop Incomplete)
      unmatched <- foldHistory db c rows $ \rest row -> case rest of
        x:xs | x==row -> pure xs
        _ -> stop Incomplete
      unless (null unmatched) (stop Incomplete)
      checkProjections False db c runs
      pure replay

inspectWith :: PostgreSQL -> Connection -> Bool -> Maybe Replay -> IO (Audit,Replay)
inspectWith db c serving cached = do
  history <- inspectHistory db c serving 3 cached
  full <- readAudit db c history
  pure (full,history)

inspect :: PostgreSQL -> Connection -> Bool -> IO Audit
inspect db c serving = fst <$> inspectWith db c serving Nothing

matches :: PostgreSQL -> Deployment -> Manifest -> Audit -> IO ()
matches db release required verified = do
  expected <- checked (parse required)
  unless (deployment expected==release) (stop Incompatible)
  actual <- makeManifest db release verified
  unless (actual == required) (stop Incomplete)

-- An operator-supplied oldest-first list, including the empty list, is an
-- explicit statement about retained administrative evidence. Never derive
-- missing history or silently adopt the ledger from a restored database.
adoptLegacy :: Bytes -> K.Backend -> Clock -> ResumePoint -> [(ActivationId,ResumePoint)]
            -> IO (Either AdminFailure ())
adoptLegacy dsn backend clock required previous =
  adopt True dsn backend clock required previous (\_ _ -> pure ())

-- Repeatable after an uncertain commit. Never switch modes to obtain a
-- manifest. The same independent old points are required even on retry.
adoptOffline :: Bytes -> K.Backend -> Clock -> Deployment -> ResumePoint -> [(ActivationId,ResumePoint)]
             -> IO (Either AdminFailure Manifest)
adoptOffline dsn backend clock release required previous =
  adopt False dsn backend clock required previous (\db -> makeManifest db release)

adopt :: Bool -> Bytes -> K.Backend -> Clock -> ResumePoint -> [(ActivationId,ResumePoint)]
      -> (PostgreSQL -> Audit -> IO a) -> IO (Either AdminFailure a)
adopt expectedServing dsn backend@(K.Backend a _ _) clock required previous result = administer $ \meter ->
  withAudit $ bracket (newPool dsn) closePool $ \p -> connection p $ \c -> do
    mark meter Protect
    protectAll c
    (i,uid,k,serving,v) <- Q.query c
      "SELECT aid,incarnation::text,lane_count,mode='serving',version FROM authority WHERE identity_bytes=? FOR UPDATE"
      (Only (blob a)) >>= single
    unless (serving==expectedServing) (stop Fenced)
    unless (v==2 || v==3) (stop Incompatible)
    db <- make p backend clock i uid k
    checkInstall c
    replay@(Replay history _ _ _) <- inspectHistory db c serving v Nothing
    unless (ResumePoint (pack history)==required) (stop Incomplete)
    checkAllocator c
    raw <- readLinks c i
    origins <- mapM (\(_,ResumePoint bytes) -> do
        (_,_,from,_,_,_,_) <- unpack bytes :: IO History
        pure from) previous
    let origin = case origins of [] -> uid; first:_ -> first
        n = fromIntegral (length previous) :: Int64
    Audit _ _ ordered headHash _ <- validate replay origin n raw
    unless ([(k',bytes) | (k',_,_,bytes) <- ordered] == [(pack key,pack point) | (key,point) <- previous]) (stop Incomplete)
    when (v==2) $ do
      mark meter InstallBatch
      installLineage c
      one $ Q.execute c "INSERT INTO lineage VALUES(?,?::uuid,?,?,?)" (i,origin,n,n,Q.Binary headHash)
      one $ Q.execute c "UPDATE authority SET version=3 WHERE aid=? AND version=2" (Only i)
    outcome <- readAudit db c replay >>= result db
    commitSQL meter c
    pure outcome

-- The host keeps the manifest independently. The plan is disposable.
prepareStop :: PostgreSQL -> Deployment -> IO (Either Failure (Manifest,PreparedStop))
prepareStop = prepareStopUsing Nothing

-- Estimated bytes for this one disposable replay. Zero forces fallback.
prepareStopWithBudget :: Integer -> PostgreSQL -> Deployment -> IO (Either Failure (Manifest,PreparedStop))
prepareStopWithBudget n = prepareStopUsing (Just n)

prepareStopUsing :: Maybe Integer -> PostgreSQL -> Deployment -> IO (Either Failure (Manifest,PreparedStop))
prepareStopUsing allowance db release = attempt $ withAudit $ snapshot db $ \c t heads -> do
  checkAllocator c
  (replay,_) <- auditWith False db c t heads
  required <- readAudit db c replay >>= makeManifest db release
  slotRef <- retain allowance replay
  let plan = PreparedStop db required slotRef
  plan `seq` pure (required,plan)

takeOfflinePrepared :: PreparedStop -> Manifest -> IO (Either AdminFailure ())
takeOfflinePrepared (PreparedStop db expected cached) required =
  withRetained cached $ \reuse -> stopSource db (Just expected) reuse required

takeOffline :: PostgreSQL -> Manifest -> IO (Either AdminFailure ())
takeOffline db = stopSource db Nothing Nothing

stopSource :: PostgreSQL -> Maybe Manifest -> Maybe Replay -> Manifest -> IO (Either AdminFailure ())
stopSource db expected cached required = administer $ \meter -> withAudit $ connection (pool db) $ \c -> do
  unless (maybe True (==required) expected) (stop Incomplete)
  mark meter Protect
  beginTransition c
  _ <- header db c " FOR UPDATE"
  checkInstall c
  cut <- checked (parse required)
  (verified,_) <- inspectWith db c True cached
  matches db (deployment cut) required verified
  finishAllocator c
  mark meter InstallBatch
  one $ Q.execute c "UPDATE authority SET mode='offline' WHERE aid=? AND mode='serving'" (Only (aid db))
  commitSQL meter c

isolateRestored :: Bytes -> K.Backend -> Clock -> Deployment -> Manifest -> IO (Either AdminFailure ())
isolateRestored dsn backend clock release required = administer $ \meter -> do
  mark meter Protect
  protected dsn backend clock $ \db c serving -> do
    inspect db c serving >>= matches db release required
    finishAllocator c
    if serving then do
      mark meter InstallBatch
      one $ Q.execute c "UPDATE authority SET mode='offline' WHERE aid=? AND mode='serving'" (Only (aid db))
      commitSQL meter c
    else exec c "ROLLBACK"

verifyOffline :: Bytes -> K.Backend -> Clock -> Deployment -> Manifest -> IO (Either Failure VerifiedRestore)
verifyOffline = verifyOfflineUsing Nothing

verifyOfflineWithBudget :: Integer -> Bytes -> K.Backend -> Clock -> Deployment -> Manifest -> IO (Either Failure VerifiedRestore)
verifyOfflineWithBudget n = verifyOfflineUsing (Just n)

verifyOfflineUsing :: Maybe Integer -> Bytes -> K.Backend -> Clock -> Deployment -> Manifest -> IO (Either Failure VerifiedRestore)
verifyOfflineUsing allowance dsn backend clock release required = attempt $
  protected dsn backend clock $ \db c serving -> do
    when serving (stop Fenced)
    (verified,replay) <- inspectWith db c False Nothing
    matches db release required verified
    requireClock db verified
    finishAllocator c
    exec c "COMMIT"
    slotRef <- retain allowance replay
    pure $! VerifiedRestore dsn backend clock release required slotRef

-- Compare the independent point with the *recorded* binding. The current
-- replay registry may include additional programs. Its compatibility with
-- the current history has already been checked by the full semantic audit.
bindingAt :: PostgreSQL -> Deployment -> Manifest -> ActivationId -> Audit -> IO (Maybe Bytes)
bindingAt db release required key verified@(Audit history _ links _ _) = do
  _ <- keyBytes key
  cut <- checked (parse required)
  unless (deployment cut==release && scopeId cut==identity history) (stop Incompatible)
  case find (\(k,_,_,_) -> k==pack key) links of
    Nothing -> do
      -- Only the exact source or a chain containing that exact source cut
      -- can establish absence. Older or unrelated copies remain unresolved.
      if source cut==incarnation db then matches db release required verified
        else unless (any (\(_,uid,_,bytes) -> uid==source cut && bytes==manifestBytes required) links) (stop Incomplete)
      pure Nothing
    Just (_,from,target,recorded) -> do
      unless (recorded==manifestBytes required && source cut==from) (stop Incompatible)
      pure (Just target)

-- Token-bearing operations retain the exact registry requirement.
statusOf :: PostgreSQL -> Bool -> Deployment -> Manifest -> ActivationId -> Audit -> IO ActivationStatus
statusOf db serving release required key verified = do
  cut <- checked (parse required)
  current <- makeManifest db release verified >>= checked . parse
  unless (registry cut==registry current) (stop Incompatible)
  found <- bindingAt db release required key verified
  pure $ case found of
    Nothing -> NotSeen
    Just target ->
      let lifetime = Lifetime target required key
      in if serving && target==incarnation db then Active lifetime else Replaced lifetime

-- One read-only MVCC view of header, history, projections and activation
-- chain. No row locks. Mutating ceremonies lock the target before replay.
readStatus :: Bytes -> K.Backend -> Clock -> IO ()
           -> (PostgreSQL -> Connection -> Bool -> Audit -> IO a) -> IO (Either Failure a)
readStatus dsn backend@(K.Backend a _ _) clock barrier use = attempt $
  withAudit $ bracket (newPool dsn) closePool $ \p -> connection p $ \c -> do
    exec c "BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY"
    (i,uid,k,serving) <- Q.query c
      "SELECT aid,incarnation::text,lane_count,mode='serving' FROM authority WHERE identity_bytes=?"
      (Only (blob a)) >>= single
    db <- make p backend clock i uid k
    _ <- headerFor serving db c ""
    checkInstall c
    barrier
    verified <- inspectHistory db c serving 3 Nothing >>= readAudit db c
    result <- use db c serving verified
    exec c "COMMIT"
    pure result

-- | Historical evidence only. Supply programs for today's entire history
-- and the original deployment, manifest and key. No clock or allocator
-- readiness is inferred. This value cannot be passed to openActivated.
inspectActivation :: Bytes -> K.Backend -> Clock -> Deployment -> Manifest -> ActivationId
                  -> IO (Either Failure ActivationEvidence)
inspectActivation dsn backend clock release point key =
  readStatus dsn backend clock (pure ()) $ \db _ serving verified -> do
    found <- bindingAt db release point key verified
    pure $ case found of
      Nothing -> NotRecorded
      Just target | target /= incarnation db -> ActivationSuperseded
                  | serving -> CurrentServing
                  | otherwise -> CurrentOffline

checkActivation :: Bytes -> K.Backend -> Clock -> Deployment -> Manifest -> ActivationId
                -> IO (Either Failure ActivationStatus)
checkActivation = checkActivationWith (pure ())

checkActivationWith :: IO () -> Bytes -> K.Backend -> Clock -> Deployment -> Manifest -> ActivationId
                    -> IO (Either Failure ActivationStatus)
checkActivationWith barrier dsn backend clock release point key =
  readStatus dsn backend clock barrier $ \db c serving verified -> do
    -- As on normal open, observe capacity without consuming a sequence
    -- value. The protected activation always checks it again under exclusion.
    checkAllocator c
    statusOf db serving release point key verified

requireClock :: PostgreSQL -> Audit -> IO ()
requireClock db (Audit (_,_,_,_,floorTime,_,_) _ _ _ _) = do
  _ <- sample db floorTime
  pure ()

-- | A point-in-time host readiness probe on a previously audited handle.
-- No state changes, reservation, grant or external action.
checkReady :: PostgreSQL -> IO (Either Failure Time)
checkReady db = attempt $ snapshot db $ \c floorTime _ -> do
  checkAllocator c
  sample db floorTime

activate :: VerifiedRestore -> ActivationId -> IO (Either AdminFailure ServingLifetime)
activate = activateWith (const (pure ()))

activateWith :: (Boundary -> IO ()) -> VerifiedRestore -> ActivationId
             -> IO (Either AdminFailure ServingLifetime)
activateWith barrier (VerifiedRestore dsn backend clock release point slotRef) key = withRetained slotRef $ \cached -> administer $ \meter -> do
  mark meter Protect
  protected dsn backend clock $ \db c serving -> do
    -- A competing activation or a lost reply requires the ordinary
    -- historical lookup, including valid extensions of the original cut.
    let reuse = if serving || incarnation db /= sourceCut then Nothing else cached
        sourceCut = case cached of
          Just (Replay (_,_,uid,_,_,_,_) _ _ _) -> uid
          Nothing -> incarnation db
    (verified@(Audit _ _ _ old _),_) <- inspectWith db c serving reuse
    state <- statusOf db serving release point key verified
    case state of
      Active target -> finishAllocator c >> exec c "ROLLBACK" >> pure target
      Replaced _ -> stop Fenced
      NotSeen -> do
        when serving (stop Fenced)
        matches db release point verified
        requireClock db verified
        finishAllocator c
        mark meter InstallBatch
        Only target <- Q.query c
          "UPDATE authority SET incarnation=gen_random_uuid(),mode='serving' WHERE aid=? AND mode='offline' RETURNING incarnation::text"
          (Only (aid db)) >>= single
        let bytes = manifestBytes point
            next = advance old (pack key,incarnation db,target,bytes)
        one $ Q.execute c
          "INSERT INTO activation(aid,request_bytes,source_uid,target_uid,required_point) VALUES(?,?,?::uuid,?::uuid,?)"
          (aid db,blob key,incarnation db,target,Q.Binary bytes)
        one $ Q.execute c "UPDATE lineage SET depth=depth+1,head=? WHERE aid=? AND head=?"
          (Q.Binary next,aid db,Q.Binary old)
        barrier BeforeSQLCommit
        commitSQL meter c
        barrier AfterSQLCommit
        pure (Lifetime target point key)

-- The target, its activation and the full current audit share one snapshot.
-- Subsequent legitimate writes may extend any of the covered lanes.
openActivated :: Bytes -> K.Backend -> Clock -> Deployment -> ServingLifetime -> IO (Either Failure PostgreSQL)
openActivated = openActivatedUsing Cache.empty

openActivatedWithCache :: Integer -> Bytes -> K.Backend -> Clock -> Deployment -> ServingLifetime -> IO (Either Failure PostgreSQL)
openActivatedWithCache = openActivatedUsing . Cache.budgeted

openActivatedWithHints :: Integer -> [Run] -> Bytes -> K.Backend -> Clock -> Deployment -> ServingLifetime -> IO (Either Failure PostgreSQL)
openActivatedWithHints bytes hints = openActivatedUsing (Cache.hinted bytes hints)

openActivatedWithSharedCache :: Integer -> [Run] -> Bytes -> K.Backend -> Clock -> Deployment -> ServingLifetime -> IO (Either Failure PostgreSQL)
openActivatedWithSharedCache bytes hints = openActivatedUsing (Cache.sharedBudget bytes hints)

openActivatedUsing :: Cache.Cache -> Bytes -> K.Backend -> Clock -> Deployment -> ServingLifetime -> IO (Either Failure PostgreSQL)
openActivatedUsing budget dsn backend clock release expected@(Lifetime uid point key) =
  openWith False budget dsn backend clock $ \db verified -> do
    unless (incarnation db==uid) (stop Fenced)
    result <- statusOf db True release point key verified
    unless (result==Active expected) (stop Fenced)
    requireClock db verified
