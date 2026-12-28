-- One recency order. Reserve space for the newest small entries, and
-- allow other small histories to use the same pool as longer entries.
module Synaphe.Storage.PostgreSQL.Cache
  ( Cache, empty, lookupRun, admit, committed, usage, primed, hinted, priority, finishPriming, readMiss, limited, tiered
  , hotLimit, fits, keepsBase, estimated, remainingBytes, budgeted, cleared, within, policyOf
  , sharedBudget, sharesBudget, smallLimit, leaveRoom, allocateResidual, crossingFits, residentPolicy, verifiedMiss, selectedHeads, validHints
  , Footprint, initial, account, plan, Plan, CachePreview(..), comparePlan ) where

import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Synaphe.Storage (Run, Image, Failure(..))
import Data.List (sortOn)
import Data.Ord (Down(..))
import Control.Monad (unless)
import qualified Synaphe.Storage.Backend as K
import Numeric.Natural (Natural)

data Entry a = Entry !a !Integer !Integer !Integer
type Cache = Pool K.StoredRun
data Pool a = Cache
  { count :: !Int, reserve :: !Integer, capacity :: !Integer, longest :: !Integer
  , floorCost :: !Integer, tick :: !Integer, used :: !Integer
  , rows :: !(Map.Map Run (Entry a)), ages :: !(Map.Map Integer Run)
  , sharesBudget :: !Bool, partial :: !(Maybe (Run,Integer)), ranks :: !(Map.Map Run Int), deferred :: !(Maybe [Run]) }

-- Cost units are one eighth of estimated heap bytes. The step floor
-- charges even very short receipts for indexes and decoded objects.
empty :: Cache
empty = budgeted (1024*1024*1024)

budgeted :: Integer -> Cache
budgeted heapBytes =
  let total = max 0 heapBytes `div` 8
  in Cache 128 (min (total `div` 8) (8*1024*1024)) total (min total hotLimit) 320 0 0 Map.empty Map.empty False Nothing Map.empty Nothing

-- Limit candidate selection to currently attainable bytes. Restore the
-- handle policy after admission so that later releases can be reclaimed.
within :: Integer -> Cache -> Cache
within bytes c = trim c {capacity=cap, reserve=min cap (reserve c), longest=min cap (longest c)}
  where cap = min (capacity c) (max 0 bytes `div` 8)

policyOf :: Cache -> Cache -> Cache
policyOf original c = c {capacity=capacity original, reserve=reserve original,
                          longest=longest original, count=count original, floorCost=floorCost original}

hotLimit :: Integer
hotLimit = 64*1024*1024

-- Scaled byte-only budgets for the eviction and single-tier controls.
limited :: Int -> Integer -> Cache
limited n bytes = tiered n bytes 0

tiered :: Int -> Integer -> Integer -> Cache
tiered n bytes big = Cache (max 0 n) (max 0 bytes) (max 0 bytes+max 0 big)
                     (max 0 big) 0 0 0 Map.empty Map.empty False Nothing Map.empty Nothing

cleared :: Cache -> Cache
cleared c = c { rows=Map.empty, ages=Map.empty, used=0, deferred=[] <$ deferred c }

-- A hint is an ordering of run IDs, never a state or an authority decision.
-- Consume at most 128 inputs. Discard all ranks on installation.
hinted :: Integer -> [Run] -> Cache
hinted bytes hints = (budgeted bytes)
  { ranks=Map.fromListWith min (zip (take 128 hints) [0..]), deferred=Just [] }

-- Opt-in co-resident prefix retention. All limits below are cost units.
sharedBudget :: Integer -> [Run] -> Cache
sharedBudget bytes hints = (hinted bytes hints) {sharesBudget=True}

smallLimit :: Cache -> Integer
smallLimit c = min hotLimit (capacity c `div` 4)

leaveRoom :: Integer -> Cache -> Cache
leaveRoom small c = c {longest=min (longest c) (capacity c-group),
                        reserve=group}
  where group = min hotLimit (min (capacity c `div` 2) small)

-- Rank complete histories exactly as the verified open does. Reserve the
-- residual for one omitted history, using projections only to choose a cap.
allocateResidual :: [(Run,Integer,Integer)] -> Cache -> Cache
allocateResidual weights c = c {partial = fmap (\rid -> (rid,room)) omitted}
  where
    ordered = sortOn (\(r,bytes,_) -> (priority c r, Down bytes,r)) weights
    -- Use the serving policy's actual priming and victim order. Charges
    -- already include the receipt floor from cacheSelection.
    zero = c { rows=Map.empty, ages=Map.empty, used=0, tick=0 }
    simulate pool (rid,_,charge) = primeBy id (K.RunHead rid 1) charge pool
    placed = foldl' simulate zero ordered
    room = max 0 (capacity placed - used placed)
    omitted = case [rid | (rid,_,_) <- ordered, Map.notMember rid (rows placed)] of
      rid:_ -> Just rid
      [] -> Nothing

crossingFits :: Cache -> Run -> Natural -> Integer -> Bool
crossingFits c rid n bytes = fits c n bytes && case partial c of
  Just (r,room) | sharesBudget c -> r==rid && cost c n bytes<=room
  _ -> True

-- Count verified reads even when a prefix cannot enter the pool. Reuse the
-- existing access clock and resident timestamps, including at exact capacity.
missed :: Cache -> Cache
missed c = c {tick=tick c+1}

-- Retain a verified fallback that fits beside the existing residents. The
-- complete run's actual charge becomes known only after the last replay page.
residentPolicy :: Run -> Cache -> Cache
residentPolicy rid c
  | sharesBudget c = c {capacity=room, reserve=min room (reserve c), longest=min room (longest c)}
  | otherwise = c
  where
    others = remove rid c
    room = max 0 (capacity c - used others - metadata others)

-- Run inside updateCache, using the current process allowance. Simulate the
-- actual trim (including the small-history reserve and count bound). A cold
-- victim cannot pay for an extension which would also evict a recent run.
verifiedMiss :: Natural -> K.StoredRun -> Integer -> Maybe (K.StoredRun,Integer) -> Cache -> Cache
verifiedMiss copied run bytes fallback c
  | not (sharesBudget c) = readMiss saved weight (missed c)
  | otherwise = if tick next == tick c then missed next else next
  where
    K.RunHead rid n = K.runHead run
    (saved,weight) = case fallback of
      Just prefix | not (fits c n bytes) -> prefix
      _ -> (run,bytes)
    trial = readMiss run bytes c
    victims = Map.elems (Map.difference (rows c) (rows trial))
    agesLost = [tick c - stamp | Entry _ _ _ stamp <- victims]
    debt = sum [toInteger k | Entry old _ _ _ <- victims, K.RunHead _ k <- [K.runHead old]]
    affordable = case agesLost of
      [] -> True
      xs -> minimum xs >= 24 && minimum xs * toInteger copied >= 2 * debt
    -- At exact capacity an absent history cannot even establish a base.
    -- Allow one replacement here, but never a cascade of hot evictions.
    firstBase = Map.notMember rid (rows c) && remainingBytes c < 8 * floorCost c
                && length victims == 1
    next
      | fits c n bytes && (affordable || firstBase) = trial
      | Just (prefix,w) <- fallback, K.RunHead _ k <- K.runHead prefix,
        fits (residentPolicy rid c) k w = readMiss prefix w c
      | otherwise = c

validHints :: Map.Map Run a -> Cache -> Cache
validHints runs c = c {ranks=Map.intersection (ranks c) runs}

selectedHeads :: Cache -> [(K.RunHead,Integer)]
selectedHeads c = [(K.runHead r,8*w) | Entry r _ w _ <- Map.elems (rows c)]

priority :: Cache -> Run -> Int
priority c rid = Map.findWithDefault 128 rid (ranks c)

finishPriming :: Cache -> Cache
finishPriming c = foldr touch (c {ranks=Map.empty}) (sortOn snd (Map.toList (ranks c)))
  where
    touch (rid,_) acc = case lookupRun rid acc of
      Nothing -> acc
      Just (r,b) -> admit r b acc

-- Bounded second-touch queue of IDs. Its estimated 256 bytes per
-- entry count against both budgets. Never discard a useful base for an ID.
metadata :: Pool a -> Integer
metadata c = maybe 0 ((32*) . toInteger . length) (deferred c)

readMiss :: K.StoredRun -> Integer -> Cache -> Cache
readMiss run bytes c
  | Just ids <- deferred c, Map.notMember rid (rows c), Map.size (rows c)>=count c,
    fits c n bytes, notElem rid ids, used c+metadata next<=capacity c = next
  | otherwise = admit run bytes c
  where
    K.RunHead rid n = K.runHead run
    next=c {deferred=fmap (take 128 . (rid:)) (deferred c)}


usage :: Pool a -> (Int,Integer)
usage c = (Map.size (rows c),sum [b | Entry _ b _ _ <- Map.elems (rows c)])

estimated :: Pool a -> Integer
estimated c = 8*(used c+metadata c)

remainingBytes :: Pool a -> Integer
remainingBytes c = max 0 (8*capacity c-estimated c)

keepsBase :: Pool a -> Bool
keepsBase c = longest c > 0

cost :: Pool a -> Natural -> Integer -> Integer
cost c n bytes = max bytes (toInteger n * floorCost c)

fits :: Pool a -> Natural -> Integer -> Bool
fits c n bytes = count c>0 && cost c n bytes <= max (reserve c) (longest c)

lookupRun :: Run -> Cache -> Maybe (K.StoredRun,Integer)
lookupRun rid c = do
  Entry run bytes _ _ <- Map.lookup rid (rows c)
  pure (run,bytes)

primed :: K.StoredRun -> Integer -> Cache -> Cache
primed = primeBy K.runHead

primeBy :: (a -> K.RunHead) -> a -> Integer -> Pool a -> Pool a
primeBy getHead run bytes c
  | Map.size (rows c) >= count c = c
  | used c + w > capacity c && (w > reserve c || not (Map.null (ranks c))) = c
  | otherwise = admitBy getHead run bytes c
  where K.RunHead _ n = getHead run
        w = cost c n bytes

committed :: K.StoredRun -> Integer -> Cache -> Cache
committed run bytes c
  -- Use residual room for small overflows by keeping the adjacent base.
  -- When the pool is already full or growth needs more than a minimum row,
  -- ordinary admission lets it displace a colder history.
  | sharesBudget c, Just (Entry old w charge _) <- Map.lookup rid (rows c),
    K.RunHead _ k <- K.runHead old, k+1==n,
    let excess = used c + metadata c - charge + cost c n (w+bytes) - capacity c,
    remainingBytes c>=8*floorCost c && excess>0 && excess<=cost c 1 bytes = c
  | n == 1 = admit run bytes c
  | Just (old,w) <- lookupRun rid c, K.RunHead _ k <- K.runHead old, k+1 == n =
      admit run (w+bytes) c
  | otherwise = c
  where K.RunHead rid n = K.runHead run

remove :: Run -> Pool a -> Pool a
remove rid c = case Map.lookup rid (rows c) of
  Nothing -> c
  Just (Entry _ _ w age) -> c { used=used c-w, rows=Map.delete rid (rows c), ages=Map.delete age (ages c) }

admit :: K.StoredRun -> Integer -> Cache -> Cache
admit = admitBy K.runHead

admitBy :: (a -> K.RunHead) -> a -> Integer -> Pool a -> Pool a
admitBy getHead run bytes c
  | Just (Entry old _ _ _) <- Map.lookup rid (rows c), K.RunHead _ k <- getHead old, k > n = c
  | not (fits c n bytes) = if keepsBase c then c else remove rid c
  | sharesBudget c && Map.notMember rid (rows inserted) && Map.member rid (rows c) = c
  | otherwise = inserted
  where
    inserted = trim base { used=used base+w, tick=stamp,
      rows=Map.insert rid (Entry run bytes w stamp) (rows base),
      ages=Map.insert stamp rid (ages base) }
    K.RunHead rid n = getHead run
    w = cost c n bytes
    base = (remove rid c) {deferred=fmap (filter (/=rid)) (deferred c)}
    stamp = tick c+1

trim :: Pool a -> Pool a
trim c
  | used c+metadata c>capacity c, Just (_:_) <- deferred c = trim c {deferred=Just []}
  | Map.size (rows c) <= count c && used c <= capacity c = c
  | otherwise = case filter (`Set.notMember` protected) oldest of
      victim:_ -> trim (remove victim c)
      [] -> trim (remove (snd (Map.findMin (ages c))) c)
  where
    oldest = Map.elems (ages c)
    protected = snd (foldl' keep (reserve c,Set.empty) (reverse oldest))
    keep (left,chosen) r = case rows c Map.! r of
      Entry _ _ w stamp | w <= left && (not (sharesBudget c) || tick c-stamp<26) -> (left-w,Set.insert r chosen)
      _ -> (left,chosen)

-- Mirrors the accounting in rememberChange using only authenticated row
-- pointers and encoded body lengths. No-run decisions carry no run charge.
data Footprint = Footprint !(Map.Map Run (K.RunHead,Integer)) !(Maybe (K.RunHead,Integer))

initial :: Footprint
initial = Footprint Map.empty Nothing

account :: Cache -> Footprint -> Maybe K.RunHead -> Int -> Either Failure Footprint
account _ fp Nothing _ = Right fp
account policy (Footprint seen prior) (Just tip@(K.RunHead rid n)) size = do
  let (old@(K.RunHead _ previous),w) = Map.findWithDefault (K.RunHead rid 0,0) rid seen
      total = w+toInteger size
      base | previous>0 && keepsBase policy && crossingFits policy rid previous w && not (crossingFits policy rid n total) = Just (old,w)
           | otherwise = prior
  unless (n==previous+1) (Left Corrupt)
  total `seq` pure (Footprint (Map.insert rid (tip,total) seen) base)

-- Inert images cannot be fed to the serving cache. Only current images
-- exist at the end of the fold. A selected older base needs real replay.
type Plan = Pool (K.RunHead,Maybe Image)
data CachePreview = CacheMatched !Int !Integer !Integer | CacheNeedsReplay !Int
                  deriving (Eq,Show)

plan :: Cache -> Footprint -> [(K.RunHead,Image)] -> Either Failure Plan
plan input (Footprint weights crossing) images = do
  let policy = input {ranks=Map.intersection (ranks input) weights}
  unless (map fst images==map fst (Map.elems weights)) (Left Corrupt)
  let zero=policy {rows=Map.empty,ages=Map.empty,used=0,tick=0}
      complete = [((h,Just img),w) | ((h,img),w)<-zip images (map snd (Map.elems weights))]
      ridOf ((K.RunHead r _,_),_) = r
      rank item = (priorityFor (ridOf item),Down (snd item))
      priorityFor rid = Map.findWithDefault 128 rid (ranks policy)
      ranked = case crossing of
        Just (h@(K.RunHead r _),w) | priorityFor r<128 && not (sharesBudget policy) -> sortOn rank (((h,Nothing),w):complete)
        Just (h,w) -> sortOn rank complete ++ [((h,Nothing),w)]
        Nothing -> sortOn rank complete
      placed = foldl (\c (v,w) -> primeBy fst v w c) zero ranked
      touch (rid,_) c = case Map.lookup rid (rows c) of
        Just (Entry v w _ _) -> admitBy fst v w c
        Nothing -> c
  pure $! foldr touch (placed {ranks=Map.empty}) (sortOn snd (Map.toList (ranks policy)))

comparePlan :: Plan -> Cache -> Either Failure CachePreview
comparePlan proposed verified = do
  let inspect (rid,Entry (h,v) b w age) = do
        Entry r size charge stamp <- maybe (Left Corrupt) Right (Map.lookup rid (rows verified))
        unless ((h,b,w,age)==(K.runHead r,size,charge,stamp)) (Left Corrupt)
        case v of
          Nothing -> pure (1::Int)
          Just img -> do
            unless (img==K.imageOf r) (Left Corrupt)
            pure 0
      (n,volume)=usage proposed
  unless (ages proposed==ages verified && estimated proposed==estimated verified &&
          usage proposed==usage verified) (Left Corrupt)
  missing <- sum <$> mapM inspect (Map.toList (rows proposed))
  pure $! if missing==0 then CacheMatched n volume (estimated proposed) else CacheNeedsReplay missing
