{-# LANGUAGE OverloadedStrings, GeneralizedNewtypeDeriving, DeriveGeneric #-}
-- Compact, independently retained commitments. Receipt rows themselves are
-- the immutable parts. No serialization of a previous manifest inside a cut.
module Synaphe.Storage.PostgreSQL.Lineage where

import Control.Monad (unless,when,foldM,forM_)
import qualified Crypto.Hash.SHA256 as SHA
import Data.Binary (Binary,encode,decodeOrFail)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as BL
import Data.Int (Int64)
import Data.List (sort)
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Database.PostgreSQL.Simple (Connection,Only(..))
import qualified Database.PostgreSQL.Simple as Q
import GHC.Generics (Generic)
import Synaphe (Time)
import Synaphe.Storage
import qualified Synaphe.Storage.Backend as K
import Synaphe.Storage.Program (programFormat)
import Synaphe.Storage.PostgreSQL.SQL

type Entry = (Int,Int64,Int64,Int64,Bytes,Maybe Int64,Maybe Int64,Bytes)
type History = (Authority,Epoch,Bytes,Bytes,Time,[Tip],[Entry])
newtype ResumePoint = ResumePoint Bytes deriving (Eq,Binary)
newtype ActivationId = ActivationId String deriving (Eq,Show,Binary)
newtype Deployment = Deployment Bytes deriving (Eq,Show,Binary)
newtype Manifest = Manifest Bytes deriving (Eq,Binary)
data Cut = Cut { scopeId :: Bytes, source :: Bytes, deployment :: Deployment,
                 registry :: Bytes, floorAt :: Time, lanes :: [(Tip,Bytes)],
                 depth :: Int64, chain :: Bytes } deriving (Eq,Generic)
instance Binary Cut

type Link = (Bytes,Bytes,Bytes,Bytes)
type Index = Map.Map (Int,Int64) (Tip,Bytes)
type Ceilings = Map.Map Run Fence
data Audit = Audit History Index [Link] Bytes Ceilings

-- Small facts extracted during deterministic replay. Keep the serialized
-- History format unchanged for legacy points.
data GrantEvent = Acquired !Run !Fence | Began !Run !Fence
type Events = [(Int,Int64,GrantEvent)]
data Replay = Replay History Events [K.StoredRun] Index

grantEvent :: K.Record -> Either Failure (Maybe GrantEvent)
grantEvent row = do
  acquired <- K.acquiredGrant row
  begun <- K.begunGrant row
  pure $ case (acquired,begun) of
    (Just (Grant _ r _ _ _ f _),_) -> Just (Acquired r f)
    (_,Just (Grant _ r _ _ _ f _)) -> Just (Began r f)
    _ -> Nothing

-- Activation drains writers. Unlike an arbitrary live snapshot, its cut
-- must precede every suffix row in both replay order and logical height.
-- Per-lane monotonicity means checking the first uncovered row suffices.
checkBoundary :: Index -> Time -> [Tip] -> IO ()
checkBoundary ix stamp covered = do
  let top = maximum [h | (_,_,h,_) <- covered]
  forM_ covered $ \(l,p,_,_) -> when (p < maxBound) $
    case Map.lookup (l,p+1) ix of
      Nothing -> pure ()
      Just ((_,_,h,t),_) -> unless (h > top && fromIntegral t >= stamp) (stop Incomplete)

-- All events between two cuts use the same frozen ceiling. A replacement
-- lease in that interval remains usable until the next activation.
interval :: Ceilings -> Ceilings -> Events -> IO Ceilings
interval frozen = foldM step
  where
    step acc (_,_,Acquired r f) = pure $! Map.insertWith max r f acc
    step acc (_,_,Began r f) = do
      when (maybe False (f <=) (Map.lookup r frozen)) (stop Corrupt)
      pure acc

digest :: Binary a => a -> Bytes
digest = SHA.hashlazy . encode

manifestBytes :: Manifest -> Bytes
manifestBytes (Manifest bytes) = bytes

limit :: Int
limit = 65536

parse :: Manifest -> Either Failure Cut
parse (Manifest bytes)
  | BS.length bytes > limit = Left Exhausted
  | otherwise = case decodeOrFail (BL.fromStrict bytes) of
      Right (rest,_,(tag,c))
        | tag /= ("synaphe/restore/1" :: Bytes) -> Left Incompatible
        | BL.null rest && pack (tag,c) == bytes -> Right c
      _ -> Left Corrupt

readManifest :: Bytes -> Either Failure Manifest
readManifest bytes = Manifest bytes <$ parse (Manifest bytes)

makeManifest :: PostgreSQL -> Deployment -> Audit -> IO Manifest
makeManifest db release@(Deployment name) (Audit history@(_,_,uid,_,t,tips,_) ix links headHash _) = do
  when (BS.null name || BS.length name > 1024) (stop Incompatible)
  let K.Backend _ _ ps = backendOf db
      formats = sort [pack (programFormat p) | p <- ps]
  points <- mapM (lookupTip ix) tips
  let c = Cut (identity history) uid release (digest formats) t points (fromIntegral (length links)) headHash
      bytes = pack ("synaphe/restore/1" :: Bytes,c)
  when (BS.length bytes > limit) (stop Exhausted)
  pure (Manifest bytes)

identity :: History -> Bytes
identity (a,e,_,domain,_,tips,_) = digest ("scope/1" :: Bytes,a,e,domain,length tips)

seed :: Bytes -> Bytes
seed origin = digest ("origin/1" :: Bytes,origin)

advance :: Bytes -> Link -> Bytes
advance headHash row = digest ("activation/1" :: Bytes,headHash,row)

-- Each lane is independent of the order in which concurrent commits
-- became visible. Include the position and every canonical receipt field.
indexOf :: History -> Index
indexOf (_,_,_,_,_,tips,rows) = foldl' add initialIndex rows
  where
    initialIndex = Map.fromList [((l,0),((l,0,0,0),digest ("lane/1"::Bytes,l))) | (l,_,_,_) <- tips]
    add ix row@(l,p,h,t,_,_,_,_) =
      let previous = snd (ix Map.! (l,p-1)) -- contiguous positions proved by auditWith
          next = digest (previous,row)
      in next `seq` Map.insert (l,p) ((l,p,h,t),next) ix

lookupTip :: Index -> Tip -> IO (Tip,Bytes)
lookupTip ix tip@(l,p,_,_) = case Map.lookup (l,p) ix of
  Just pair@(actual,_) | tip == actual -> pure pair
  _ -> stop Incomplete

readLinks :: Connection -> Int64 -> IO [Link]
readLinks c i = Q.query c
  "SELECT request_bytes,source_uid::text,target_uid::text,required_point FROM activation WHERE aid=?" (Only i)

-- Legacy adoption is explicitly anchored by independent evidence. The
-- old full points remain readable and are checked against actual prefixes.
validate :: Replay -> Bytes -> Int64 -> [Link] -> IO Audit
validate (Replay history@(_,_,current,_,now,tips,rows) events _ ix) origin legacy links = do
  let byOrigin = Map.fromList [(uid,row) | row@(_,uid,_,_) <- links]
      widthOf = length tips
      walk uid seen n priorHash priorTime priorTips frozen acquired pending remaining acc
        | Map.null remaining = do
            unless (uid==current && n>=legacy) (stop Incomplete)
            _ <- interval frozen acquired pending
            pure (Audit history ix (reverse acc) priorHash acquired)
        | otherwise = do
            row@(request,_,target,payload) <- maybe (stop Incomplete) pure (Map.lookup uid remaining)
            ident <- unpack request :: IO ActivationId
            _ <- keyBytes ident
            when (Set.member target seen) (stop Corrupt)
            (stamp,covered) <- if n < legacy then do
                ResumePoint raw <- unpack payload
                old@(_,_,from,_,at,prior,entries) <- unpack raw :: IO History
                let cuts = Map.fromList [(l,p) | (l,p,_,_) <- prior]
                unless (identity old==identity history && from==uid &&
                        entries==[r | r@(l,p,_,_,_,_,_,_) <- rows, Just end <- [Map.lookup l cuts], p<=end]) (stop Incomplete)
                _ <- mapM (lookupTip ix) prior
                pure (at,prior)
              else do
                cut <- checked (parse (Manifest payload))
                unless (scopeId cut==identity history && source cut==uid && depth cut==n && chain cut==priorHash)
                  (stop Incomplete)
                actual <- mapM (lookupTip ix . fst) (lanes cut)
                unless (actual==lanes cut) (stop Incomplete)
                pure (floorAt cut,map fst actual)
            unless (priorTime<=stamp && stamp<=now && [l | (l,_,_,_) <- covered]==[1..widthOf] &&
                    all (\(_,_,_,t) -> fromIntegral t<=stamp) covered &&
                    and (zipWith (\(_,p,_,_) (_,q,_,_) -> p<=q) priorTips covered)) (stop Incomplete)
            checkBoundary ix stamp covered
            let ends = Map.fromList [(l,p) | (l,p,_,_) <- covered]
                (here,later) = span (\(l,p,_) -> Just p <= Map.lookup l ends) pending
            ceilings <- interval frozen acquired here
            -- Pre-v3 writers had no activation fence. Keep their genuine
            -- historical sends, but fence outstanding grants on open.
            let after = if n < legacy then Map.empty else ceilings
                next = advance priorHash row
            next `seq` walk target (Set.insert target seen) (n+1) next stamp covered after ceilings later (Map.delete uid remaining) (row:acc)
  unless (Map.size byOrigin == length links && legacy>=0 &&
          Set.size (Set.fromList [k | (k,_,_,_) <- links])==length links) (stop Corrupt)
  walk origin (Set.singleton origin) 0 (seed origin) 0 [] Map.empty Map.empty events byOrigin []

readAudit :: PostgreSQL -> Connection -> Replay -> IO Audit
readAudit db c history = do
  (origin,legacy,total,expected) <- Q.query c
    "SELECT origin::text,legacy_count,depth,head FROM lineage WHERE aid=?" (Only (aid db)) >>= single
  links <- readLinks c (aid db)
  unless ((total::Int64) == fromIntegral (length links)) (stop Incomplete)
  verified@(Audit _ _ _ actual _) <- validate history origin legacy links
  unless (actual == expected) (stop Incomplete)
  pure verified

-- A sequence is not transaction history. Never consume a value to probe
-- it. Only a strictly increasing, non-cycling, cache-one allocator is safe.
checkAllocator :: Connection -> IO ()
checkAllocator c = do
  Only high <- Q.query_ c "SELECT coalesce(max(rid),0) FROM run" >>= single
  (lastId,called,upper,valid) <- Q.query_ c
    "SELECT r.last_value,r.is_called,s.seqmax, s.seqincrement=1 AND s.seqmin=1 AND s.seqcache=1 AND NOT s.seqcycle AND \
    \s.seqrelid=pg_get_serial_sequence('synaphe08.run','rid')::regclass \
    \FROM synaphe08.run_rid_seq r CROSS JOIN pg_sequence s WHERE s.seqrelid='synaphe08.run_rid_seq'::regclass" >>= single
  unless valid (stop Incompatible)
  let candidate = toInteger (lastId::Int64) + if called then 1 else 0
  when (candidate>toInteger (upper::Int64)) (stop Exhausted)
  when (candidate<=toInteger (high::Int64)) (stop Incomplete)
