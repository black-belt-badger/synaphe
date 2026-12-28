{-# LANGUAGE OverloadedStrings #-}
-- A diagnostic has no path to a handle, cache install, journal write or delivery.
module Synaphe.Storage.PostgreSQL.Independent
  (Registration(..), Inverse(..), PrefixRequest(..), LifetimeScope(..), PrefixResult(..)
  , registeredRequest, registeredBackend, capturePrefix, comparePrefix, CheckpointStage(..), observePrefix, observeDetailed
  , PrefixReport(..), PrefixStage(..), CachePreview(..), inspectPrefix, inspectSharedPrefix
  , CaptureStage(..), observeCapture) where

import Control.Exception (bracket)
import Control.Monad (unless,when)
import qualified Data.ByteString as B
import Data.List (nub)
import Data.IORef
import Synaphe.Storage.PostgreSQL.Cache (CachePreview(..))
import qualified Data.Map.Strict as M
import qualified Data.Set as Set
import qualified Database.PostgreSQL.Simple as Q
import Database.PostgreSQL.Simple (Only(..))
import Synaphe (Time)
import Synaphe.Storage
import qualified Synaphe.Storage.Backend as K
import Synaphe.Storage.Program (Registration(..), Inverse(..), Program(..), programFormat)
import qualified Synaphe.Storage.PostgreSQL.Cache as Cache
import Synaphe.Storage.PostgreSQL.Generation
import qualified Synaphe.Storage.PostgreSQL.Internal as I
import Synaphe.Storage.PostgreSQL.Lineage
import qualified Synaphe.Storage.PostgreSQL.Maintenance as A
import qualified Synaphe.Storage.PostgreSQL.Replay as Admission
import Synaphe.Storage.PostgreSQL.SQL
import Synaphe.Storage.PostgreSQL.Work (checkTimelines)

-- The terminal manifest, when supplied, is mandatory even on a candidate miss.
-- Original is for installations with no activations, never "any active copy".
data LifetimeScope = Original | Activated A.ServingLifetime
data PrefixRequest = PrefixRequest Authority Epoch Deployment Bytes [Registration]
                                   LifetimeScope (Maybe Manifest)
data PrefixResult = PrefixAgrees !Int !Integer !Integer | PrefixMiss !Failure
                  | PrefixDisagrees !Failure deriving (Eq,Show)
data CheckpointStage = CheckingPrefix | CheckedPrefix | CheckingReplay | CheckedReplay
                     | Compared deriving (Eq,Show)

-- A detailed report contains only strict diagnostics, never a recovered value.
data PrefixStage = AdmissionCheck | Destination | Eligibility | ReconstructState | Journal
                 | Suffix | Boundaries | Projections | Comparison | CacheComparison
                 deriving (Eq,Show)
data PrefixReport = PrefixReport !PrefixResult !(Maybe PrefixStage) !(Maybe CachePreview)
                  deriving (Eq,Show)
data CaptureStage = ReservedCapture | AuditedCapture | FrozenCapture | PublishedCapture
                  deriving (Eq,Show)

-- Select the workflow and inverse codecs together using the exact configuration
-- bytes verified by the launcher. The catalog belongs to the pinned executable.
registeredRequest :: [(Bytes,[Registration])] -> Authority -> Epoch -> Deployment -> Bytes
                  -> Either Failure (LifetimeScope -> Maybe Manifest -> PrefixRequest)
registeredRequest catalog authority era build configuration =
  case [rs | (key,rs) <- catalog, key==configuration] of
    [rs] | not (null rs) && not (B.null configuration) && B.length configuration<=1024 ->
      Right (PrefixRequest authority era build configuration rs)
    _ -> Left Incompatible

registeredBackend :: PrefixRequest -> K.Backend
registeredBackend (PrefixRequest a e _ _ rs _ _) = K.Backend a e (map Registered rs)

codecs :: PrefixRequest -> [K.ShadowCodec]
codecs (PrefixRequest _ _ _ _ rs _ _) =
  [K.ShadowCodec spec s a err r | Registration spec (Inverse s a err r) <- rs]

version :: Bytes
version = "synaphe/shadow/verified-prefix/2"

withSource :: Bytes -> Clock -> PrefixRequest
           -> (PostgreSQL -> Q.Connection -> Time -> [Tip] -> Time -> IO a) -> IO (Either Failure a)
withSource dsn clock req@(PrefixRequest a _ (Deployment build) bundle rs _ _) action =
  attempt $ Admission.optional (stop Contended) $ bracket (newPool dsn) closePool $ \p -> do
    let formats=map (programFormat . Registered) rs
    unless (not (null rs) && nub formats==formats &&
            all (\s -> not (B.null s) && B.length s<=1024) [build,bundle]) (stop Incompatible)
    (i,uid,k) <- connection p $ \c -> Q.query c
      "SELECT aid,incarnation::text,lane_count FROM authority WHERE identity_bytes=?" (Only (blob a)) >>= single
    db <- I.make p (registeredBackend req) clock i uid k
    snapshot db $ \c t heads -> do
      checkAllocator c
      sampled <- sample db t
      action db c t heads sampled

requireTarget :: PrefixRequest -> PostgreSQL -> Audit -> IO ()
requireTarget (PrefixRequest _ _ release _ _ target terminal) db verified@(Audit _ _ links _ _) = do
  case target of
    Original -> unless (null links) (stop Fenced)
    Activated token@(A.Lifetime uid point key) -> do
      unless (uid==incarnation db) (stop Fenced)
      found <- A.statusOf db True release point key verified
      unless (found==A.Active token) (stop Fenced)
  case terminal of
    Nothing -> pure ()
    Just required -> do
      actual <- makeManifest db release verified
      unless (actual==required) (stop Incomplete)

-- Publishing is separate from checking. A capture requires ordinary complete
-- replay by the paired registration and equality against its actual typed state.
capturePrefix :: Bytes -> Clock -> PrefixRequest -> Bytes -> IO (Either Failure ShadowPin)
capturePrefix = observeCapture (const (pure ()))

observeCapture :: (CaptureStage -> IO ()) -> Bytes -> Clock -> PrefixRequest -> Bytes -> IO (Either Failure ShadowPin)
observeCapture mark dsn clock req@(PrefixRequest _ _ release bundle _ _ _) destination =
  withSource dsn clock req $ \db c t heads sampled -> do
    when (rowCount heads>65536) (stop Exhausted)
    modern db c
    weight <- I.auditWeight db c heads
    -- Charge the former audit and publication estimates together, once.
    let amount=max 65536 (weight+weight `div` 2)
    bracket (Admission.reserveOptional amount) (mapM_ id) $ \permit -> case permit of
      Nothing -> stop Contended
      Just _ -> do
        mark ReservedCapture
        links <- readLinks c (aid db)
        cuts <- mapM (\(_,_,_,b) -> checked (parse (Manifest b))) links
        let points=Set.fromList ([(l,k) | (l,k,_,_) <- heads] ++
                    [(l,k) | cut <- cuts, ((l,pos,_,_),_) <- lanes cut,
                             k <- pos:[pos+1 | pos<maxBound]])
        (replay@(Replay _ events runs _),_) <- I.scanWith True False False Cache.empty points db c t heads
        audit@(Audit _ _ _ _ frozen) <- readAudit db c replay
        requireTarget req db audit
        point <- makeManifest db release audit
        acquired <- interval M.empty M.empty events
        mark AuditedCapture
        parts <- mapM (\r -> checked (K.checkTyped r >> K.freezeChecked (codecs req) t sampled r)) runs
        mark FrozenCapture
        -- Preserve the canonical operation order without retaining every
        -- receipt body. The cursor and this query use the same snapshot.
        ids <- Q.query c "SELECT op FROM receipt WHERE aid=? ORDER BY tick,height,lane,pos" (Only (aid db))
        let keys=[key | Only key <- ids]
        unless (toInteger (length keys)==rowCount heads) (stop Incomplete)
        result <- publish destination (version,bundle,manifestBytes point,M.toAscList frozen,M.toAscList acquired,keys,parts)
        mark PublishedCapture
        pure result

modern :: PostgreSQL -> Q.Connection -> IO ()
modern db c = do
  Only modernOnly <- Q.query c "SELECT legacy_count=0 FROM lineage WHERE aid=?" (Only (aid db)) >>= single
  unless modernOnly (stop Incompatible)

rowCount :: [Tip] -> Integer
rowCount heads = sum [toInteger n | (_,n,_,_)<-heads]

-- Retain a rolling commitment per lane plus only the activation and saved
-- boundaries and their immediate successors. Never accumulate suffix bodies.
data Scan = Scan !Index ![Bytes] !K.ShadowFold !Events !Integer !Integer !Cache.Footprint
data Candidate = Candidate !K.ShadowFold !Ceilings !Ceilings !Integer !Integer !Cache.Plan

independent :: Integer -> (PrefixStage -> IO ()) -> Cache.Cache -> Maybe Integer -> PrefixRequest -> PostgreSQL -> Q.Connection -> Time -> [Tip]
            -> Bytes -> ShadowPin -> IO Candidate
independent allowance mark budget limitTail req@(PrefixRequest a e release bundle _ _ _) db c t heads destination (Pin key) = do
  modern db c
  when (maybe False (rowCount heads-65536>) limitTail) (mark Eligibility >> stop Exhausted)
  let scope=(a,e,incarnation db,clockName (clockOf db),t,heads,[])
      zero=indexOf scope
      eligible (tag,codec,manifest) = do
        mark Eligibility
        unless (tag==version && codec==bundle) (stop Incompatible)
        cut <- checked (parse (Manifest manifest))
        let saved=map fst (lanes cut)
            floorTime=floorAt cut
            count=rowCount saved
            delta=rowCount heads-count
        unless (source cut==incarnation db && scopeId cut==identity scope && deployment cut==release &&
                floorTime<=t && count<=65536 && (delta/=0 || floorTime==t) &&
                [l | (l,_,_,_)<-saved]==[1..width db] &&
                all (\(_,pos,h,at) -> pos>=0 && h>=0 && at>=0 && fromIntegral at<=floorTime) saved &&
                and (zipWith (\(_,x,_,_) (_,y,_,_) -> x<=y) saved heads)) (stop Incomplete)
        when (maybe False (delta>) limitTail) (stop Exhausted)
        mark Destination
  mark Destination
  (_,_,manifest,prior,grants,ops,parts) <- bracket (connect destination) Q.close
    (\s -> loadWithin allowance eligible s key)
  mark Eligibility
  cut <- checked (parse (Manifest manifest))
  let saved=map fst (lanes cut)
      ends=M.fromList [(l,n) | (l,n,_,_)<-saved]
      top=maximum [h | (_,_,h,_)<-saved]
      floorTime=floorAt cut
      count=rowCount saved
  unless (count==toInteger (length ops)) (stop Incomplete)
  links <- readLinks c (aid db)
  cuts <- mapM (\(_,_,_,b) -> checked (parse (Manifest b))) links
  unless (depth cut==fromIntegral (length links)) (stop Incomplete)
  let keep=Set.fromList [(l,k) | point<-cut:cuts, ((l,pos,_,_),_)<-lanes point,
                                k<-pos:[pos+1 | pos<maxBound]]
      includeGrants=not (null links)
      step (Scan ix keys state events before after fp) row@(l,pos,h,at,op,rid,num,body) = do
        ((_,_,high,stamp),previous) <- maybe (stop Incomplete) pure (M.lookup (l,pos-1) ix)
        end <- maybe (stop Incomplete) pure (M.lookup l ends)
        tick <- natural at
        pointer <- case (rid,num) of
          (Nothing,Nothing) -> pure Nothing
          (Just i,Just j) -> Just <$> (K.RunHead <$> (Run <$> natural i) <*> natural j)
          _ -> stop Corrupt
        footprint <- checked (Cache.account budget fp pointer (B.length body))
        unless (pos>0 && h>high && at>=stamp && tick<=t) (stop Corrupt)
        let kept=if Set.member (l,pos-1) keep then ix else M.delete (l,pos-1) ix
            value=digest (previous,row)
            nextIndex=M.insert (l,pos) ((l,pos,h,at),value) kept
            recordEvent record = do
              event <- checked (grantEvent record)
              pure (maybe events (\x -> (l,pos,x):events) event)
        value `seq` if pos<=end then do
          unless (after==0 && tick<=floorTime) (stop Incomplete)
          remaining <- case keys of
            k:rest | k==op -> pure rest
            _ -> stop Corrupt
          ev <- if includeGrants then checked (K.decodeRecord body) >>= recordEvent else pure events
          pure $! Scan nextIndex remaining state ev (before+1) after footprint
        else do
          unless (h>top && tick>=floorTime && null keys) (stop Incomplete)
          record <- checked (K.decodeRecord body)
          unless (pack (K.recordId record)==op && K.recordTime record==tick && K.recordHead record==pointer)
            (stop Corrupt)
          mark Suffix
          nextState <- checked (K.pushShadow state record)
          mark Journal
          ev <- recordEvent record
          pure $! Scan nextIndex [] nextState ev before (after+1) footprint
  mark ReconstructState
  start <- checked (K.startShadow (backendOf db) (codecs req) floorTime t ops parts)
  mark Journal
  Scan ix leftover result backwards before after footprint <- I.foldHistory db c (Scan zero ops start [] 0 0 Cache.initial) step
  mark Boundaries
  unless (before==count && null leftover && before+after==rowCount heads &&
          (after>0 || floorTime==t)) (stop Incomplete)
  _ <- mapM (lookupTip ix) heads
  original <- mapM (lookupTip ix) saved
  unless (original==lanes cut) (stop Incomplete)
  checkBoundary ix floorTime saved
  let events=reverse backwards
      (covered,tailEvents)=span (\(l,n,_) -> Just n<=M.lookup l ends) events
  audit@(Audit _ _ _ _ frozen) <- readAudit db c (Replay scope events [] ix)
  requireTarget req db audit
  current <- makeManifest db release audit >>= checked . parse
  unless (cut { lanes=lanes current,floorAt=t }==current) (stop Incomplete)
  let base=M.fromList grants
  unless (prior==M.toAscList frozen && grants==M.toAscList base) (stop Corrupt)
  when includeGrants $ do
    actual <- interval M.empty M.empty covered
    unless (actual==base) (stop Corrupt)
  acquired <- interval frozen base tailEvents
  mark Projections
  let views=K.shadowProjections result
  checkTimelines c (aid db) [(h,ts) | (h,_,ts)<-views]
  I.compareDirectory c (aid db) [(h,v) | (h,v,_)<-views] Nothing
  planned <- checked (Cache.plan budget footprint [(h,v) | (h,v,_)<-views])
  pure $! Candidate result frozen acquired before after planned

-- Optional failures roll back the reader's cursor and any failed statement.
-- A fresh full fold always runs in the SAME snapshot with mandatory evidence.
comparePrefix :: Bytes -> Clock -> PrefixRequest -> Bytes -> ShadowPin -> IO (Either Failure PrefixResult)
comparePrefix = observePrefix (const (pure ()))

observePrefix :: (CheckpointStage -> IO ()) -> Bytes -> Clock -> PrefixRequest -> Bytes -> ShadowPin
              -> IO (Either Failure PrefixResult)
observePrefix markStage dsn clock req destination pin =
  fmap (fmap (\(PrefixReport answer _ _) -> answer)) $
    observeDetailed markStage (1024*1024*1024) Nothing dsn clock req destination pin

-- Maximum estimated cache bytes and an optional maximum tail length.
-- Limits can only suppress optional work. They never authorize recovery.
inspectPrefix :: Integer -> Maybe Integer -> Bytes -> Clock -> PrefixRequest -> Bytes -> ShadowPin
              -> IO (Either Failure PrefixReport)
inspectPrefix = observeDetailed (const (pure ()))

inspectSharedPrefix :: Integer -> [Run] -> Maybe Integer -> Bytes -> Clock -> PrefixRequest -> Bytes -> ShadowPin -> IO (Either Failure PrefixReport)
inspectSharedPrefix bytes hints = observePolicy (const (pure ())) (Cache.sharedBudget bytes hints)

observeDetailed :: (CheckpointStage -> IO ()) -> Integer -> Maybe Integer -> Bytes -> Clock -> PrefixRequest
                -> Bytes -> ShadowPin -> IO (Either Failure PrefixReport)
observeDetailed markStage bytes = observePolicy markStage (Cache.budgeted bytes)

observePolicy :: (CheckpointStage -> IO ()) -> Cache.Cache -> Maybe Integer -> Bytes -> Clock -> PrefixRequest -> Bytes -> ShadowPin -> IO (Either Failure PrefixReport)
observePolicy markStage cachePolicy tailLimit dsn clock req@(PrefixRequest _ _ _ _ _ _ terminal) destination pin =
  withSource dsn clock req $ \db c t heads sampled -> do
    markStage CheckingPrefix
    stage <- newIORef AdmissionCheck
    amount <- max 65536 <$> I.auditWeight db c heads
    room <- Admission.freeCacheBytes
    let budget=Cache.within room cachePolicy
        full candidate = do
          markStage CheckingReplay
          (replay@(Replay _ events runs _),warm) <- case terminal of
            Nothing -> I.streamWith True budget db c t heads
            Just _ -> I.scanWith True True False budget Set.empty db c t heads
          audit@(Audit _ _ _ _ frozen) <- readAudit db c replay
          requireTarget req db audit
          markStage CheckedReplay
          answer <- case candidate of
            Left failure -> do
              failureStage <- readIORef stage
              pure $! PrefixReport (PrefixMiss failure) (Just failureStage) Nothing
            Right (Candidate state revoked grantMap before after planned) -> do
              acquired <- interval M.empty M.empty events
              let compareRuns = do
                    unless (revoked==frozen && grantMap==acquired) (Left Corrupt)
                    mapM_ K.checkTyped runs
                    K.finishShadow state sampled runs
                  disagree at reason=PrefixReport (PrefixDisagrees reason) (Just at) Nothing
              case compareRuns of
                Left reason -> pure $! disagree Comparison reason
                Right () -> case Cache.comparePlan planned warm of
                  Left reason -> pure $! disagree CacheComparison reason
                  Right summary -> summary `seq` pure $! PrefixReport
                    (PrefixAgrees (length runs) before after) Nothing (Just summary)
          markStage Compared
          pure answer
        reserved n = bracket (Admission.reserveOptional n) (mapM_ id)
    bracket (Admission.reservePair amount) (mapM_ snd) $ \pair -> case pair of
      Nothing -> reserved amount $ \singlePermit -> case singlePermit of
        Nothing -> stop Contended
        Just _ -> markStage CheckedPrefix >> full (Left Contended)
      Just (shrink,_) -> do
        exec c "SAVEPOINT candidate"
        selection <- I.cacheSelection budget db c
        result <- attempt (independent amount (writeIORef stage) selection tailLimit req db c t heads destination pin)
        case result of
          Left _ -> exec c "ROLLBACK TO SAVEPOINT candidate"
          Right _ -> pure ()
        exec c "RELEASE SAVEPOINT candidate"
        either (const shrink) (const (pure ())) result
        markStage CheckedPrefix
        full result
