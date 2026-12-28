{-# LANGUAGE OverloadedStrings #-}
-- | Opt-in diagnostic only. Only the ordinary audit can populate the serving cache,
-- supply an SQL projection, submit work or obtain a sender continuation.
module Synaphe.Storage.PostgreSQL.Shadow
  (ShadowCodec(..), ShadowPin, ShadowResult(..), installShadow, pinBytes, readPin
  , Registration(..), Inverse(..), PrefixRequest(..), LifetimeScope(..), PrefixResult(..)
  , registeredRequest, registeredBackend, capturePrefix, comparePrefix
  , PrefixReport(..), PrefixStage(..), CachePreview(..), inspectPrefix, inspectSharedPrefix
  , captureShadow, compareShadow, compareShadowSuffix, reopenCompared) where

import Control.Exception (bracket)
import Control.Monad (unless,when,zipWithM_,forM_,foldM)
import Data.List (partition)
import qualified Data.ByteString as B
import qualified Data.Map.Strict as Map
import qualified Database.PostgreSQL.Simple as Q
import Synaphe.Storage.PostgreSQL.Generation
import Synaphe.Storage.PostgreSQL.Independent
import Synaphe (Time)
import Synaphe.Storage
import qualified Synaphe.Storage.Backend as K
import Synaphe.Storage.Backend (ShadowCodec(..))
import Synaphe.Storage.PostgreSQL.Internal (auditWeight,scanWith,openAudited)
import qualified Data.Set as Set
import qualified Synaphe.Storage.PostgreSQL.Cache as Cache
import Synaphe.Storage.PostgreSQL.Lineage
import Synaphe.Storage.PostgreSQL.SQL
import qualified Synaphe.Storage.PostgreSQL.Replay as Admission

data ShadowResult = Agrees Int Int | SuffixAgrees Int Int Int | ReplayOnly Failure deriving (Eq,Show)

-- A distinct database is supported. No change to the Synaphe schema.
installShadow :: Bytes -> IO (Either Failure ())
installShadow dsn = attempt $ bracket (connect dsn) Q.close $ \c -> do
  exec c "BEGIN"
  exec c "CREATE SCHEMA synaphe_shadow"
  exec c "CREATE TABLE synaphe_shadow.generation (pin bytea PRIMARY KEY CHECK(octet_length(pin)=32), payload bytea NOT NULL CHECK(octet_length(payload)<=67108864))"
  exec c "COMMIT"

-- A small, self-contained generation. Historical replies continue to
-- come from the authoritative journal. No candidate may span an activation.
data Reference = Reference Time Time Manifest Ceilings Ceilings [Entry] Events [K.StoredRun] Index

observed :: PostgreSQL -> Deployment -> Audit -> Replay -> IO Reference
observed db release verified@(Audit _ ix _ _ frozen) (Replay (_,_,_,_,t,_,rows) events runs _) = do
  manifest <- makeManifest db release verified
  now <- sample db t
  acquired <- interval Map.empty Map.empty events
  pure (Reference t now manifest frozen acquired rows events runs ix)

reference :: Bool -> PostgreSQL -> Deployment -> (Reference -> IO a) -> IO a
reference saving db release use = snapshot db $ \c t heads -> do
  -- A capture is optional. Refuse impossible generations before scanning
  -- receipts. Comparison, by contrast, must always audit the authority.
  when (saving && sum [toInteger p | (_,p,_,_) <- heads]>65536) (stop Exhausted)
  checkAllocator c
  weight <- auditWeight db c heads
  -- Comparison has both a live authority and a generation reader. Keep
  -- the complete candidate allowance separate even on tiny histories.
  let amount | saving = max 65536 (weight+div weight 2)
             | otherwise = weight+max 131072 weight
  bracket (Admission.reserveOptional amount) (mapM_ id) $ \permit ->
    case permit of
      Nothing -> stop Contended
      Just _ -> do
        (replay,_) <- scanWith True True False Cache.empty Set.empty db c t heads
        verified <- readAudit db c replay
        observed db release verified replay >>= use

tag :: Bytes
tag = "synaphe/shadow/exact/1"

opOf :: Entry -> Bytes
opOf (_,_,_,_,op,_,_,_) = op

-- Additional comparison scratch is charged in proportion to this audit.
-- These are admission weights, not a bound on the runtime heap.
scratch :: Reference -> IO a -> IO a
scratch ref action = bracket (Admission.reserveOptional (scratchWeight ref)) (mapM_ id)
  (maybe (stop Contended) (const action))

scratchWeight :: Reference -> Integer
scratchWeight (Reference _ _ _ _ _ rows _ _ _) = maximum [131072,12288*toInteger (length rows),
               24*sum [toInteger (B.length op+B.length body) | (_,_,_,_,op,_,_,body)<-rows]]

captureShadow :: PostgreSQL -> Bytes -> Deployment -> Bytes -> [ShadowCodec] -> IO (Either Failure ShadowPin)
captureShadow db destination release codec codecs = attempt $ Admission.optional (stop Contended) $ do
  when (B.null codec || B.length codec>1024) (stop Incompatible)
  reference True db release $ \(Reference t now point frozen acquired rows _ runs _) -> do
    parts <- mapM (checked . K.freezeChecked codecs t now) runs
    publish destination (tag,codec,manifestBytes point,Map.toAscList frozen,Map.toAscList acquired,map opOf rows,parts)

-- Left means the authoritative verification failed. The inner outcome
-- describes shadow data only. It can never override an authority failure.
compareShadow, compareShadowSuffix :: PostgreSQL -> Bytes -> Deployment -> Bytes -> [ShadowCodec] -> ShadowPin
                                   -> IO (Either Failure ShadowResult)
compareShadow = compareMode False
compareShadowSuffix = compareMode True

compareMode :: Bool -> PostgreSQL -> Bytes -> Deployment -> Bytes -> [ShadowCodec] -> ShadowPin
            -> IO (Either Failure ShadowResult)
compareMode suffix db destination release codec codecs pin = attempt $ Admission.optional (stop Contended) $ do
  reference False db release $ compareAt True suffix db destination codec codecs pin

-- One authoritative audit for both the ordinary open and the diagnostic.
-- This is an unpinned service open, never a replacement for openActivated.
reopenCompared :: Bytes -> K.Backend -> Clock -> Bytes -> Deployment -> Bytes -> [ShadowCodec] -> ShadowPin
               -> IO (Either Failure (PostgreSQL,ShadowResult))
reopenCompared dsn backend clock destination release codec codecs pin =
  openAudited True Cache.empty dsn backend clock $ \db _ verified replay -> do
    ref <- observed db release verified replay
    compareAt False True db destination codec codecs pin ref

compareAt :: Bool -> Bool -> PostgreSQL -> Bytes -> Bytes -> [ShadowCodec] -> ShadowPin -> Reference -> IO ShadowResult
compareAt precharged suffix db destination codec codecs (Pin key)
          ref@(Reference t now point frozen acquired rows events runs ix) = do
  result <- attempt $ (if precharged then id else scratch ref) $ do
    let accept (version,format,stored) = do
          unless (version==tag && codec==format) (stop Incompatible)
          unless (suffix || manifestBytes point==stored) (stop Incomplete)
    value@(_,_,stored,prior,grants,operations,parts) <- bracket (connect destination) Q.close
      (\c -> loadWithin (scratchWeight ref) accept c key)
    if manifestBytes point==stored then do
      unless (prior==Map.toAscList frozen && grants==Map.toAscList acquired &&
              operations==map opOf rows && length runs==length parts) (stop Corrupt)
      zipWithM_ (\r p -> checked (K.compareShadowAt codecs t now r p)) runs parts
      pure (Agrees (length runs) (B.length (pack value)))
    else do
      unless suffix (stop Incomplete)
      old <- checked (parse (Manifest stored))
      current <- checked (parse point)
      let tips = map fst (lanes old)
          ends = Map.fromList [(l,p) | (l,p,_,_) <- tips]
          covered l p = maybe False (p<=) (Map.lookup l ends)
          inside (l,p,_,_,_,_,_,_) = covered l p
          (prefix,rest) = span inside rows
          (before,after) = partition (\(l,p,_) -> covered l p) events
          count = sum (map toInteger (Map.elems ends))
      -- Only the lane vector and durable floor may advance. Check each
      -- original tip against this snapshot, including the empty-lane seed.
      unless (old { lanes=lanes current,floorAt=t }==current && floorAt old<=t &&
              [l | (l,_,_,_)<-tips]==[1..width db] && count<=65536 &&
              all (\(_,_,_,at) -> fromIntegral at<=floorAt old) tips) (stop Incomplete)
      actual <- mapM (lookupTip ix) tips
      unless (actual==lanes old) (stop Incomplete)
      forM_ (lanes current) $ \((l,p,_,_),_) -> case Map.lookup l ends of
        Just k | k==p || (k<p && Map.member (l,k+1) ix) -> pure ()
        _ -> stop Incomplete
      -- Check first uncovered rows, never just current tips or a scalar
      -- maximum. A later commit can mask an earlier hole on the same lane.
      checkBoundary ix (floorAt old) tips
      unless (not (null rest) && toInteger (length prefix)==count && not (any inside rest)) (stop Incomplete)
      base <- interval Map.empty Map.empty before
      final <- interval frozen base after
      unless (prior==Map.toAscList frozen && grants==Map.toAscList base &&
              operations==map opOf prefix && final==acquired) (stop Corrupt)
      firstFold <- checked (K.startShadow (backendOf db) codecs (floorAt old) t operations parts)
      let step state (_,_,_,_,_,_,_,body) = checked (K.decodeRecord body >>= K.pushShadow state)
      resultFold <- foldM step firstFold rest
      checked (K.finishShadow resultFold now runs)
      pure (SuffixAgrees (length runs) (length prefix) (length rest))
  pure (either ReplayOnly id result)
