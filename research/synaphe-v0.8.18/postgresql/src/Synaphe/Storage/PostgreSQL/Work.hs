{-# LANGUAGE OverloadedStrings, ScopedTypeVariables #-}
-- The kernel computes a finite timeline of hints. Time passing requires
-- index seeks only, never a polling write or replay.
module Synaphe.Storage.PostgreSQL.Work (installWork,checkWork,checkTimelines,discoverPage) where

import Control.Monad (unless,when)
import Data.Int (Int64)
import Data.List (sort)
import Data.Maybe (catMaybes,listToMaybe)
import Database.PostgreSQL.Simple (Connection, Only(..))
import qualified Database.PostgreSQL.Simple as Q
import Numeric.Natural (Natural)
import Synaphe (Time)
import Synaphe.Storage
import qualified Synaphe.Storage.Backend as K
import Synaphe.Storage.Program (frame,unframe)
import Synaphe.Storage.PostgreSQL.SQL

type Summary = (Int64,Int64,Maybe Int64)
type Point = (Int64,Int64,Bytes,Bool)
project :: Bool -> K.StoredRun -> IO (Summary,[Point])
project legacy run = pointsOf (K.runHead run,if legacy then K.legacySchedule run else K.workSchedule run)

pointsOf :: (K.RunHead,[(Time,[Reason])]) -> IO (Summary,[Point])
pointsOf (K.RunHead (Run i) j,timeline) = do
  rid <- number i
  h <- number j
  points <- mapM (\((tick,rs),future) -> do
    t <- number tick
    pure (rid,t,pack rs,future)) (zip timeline (False:repeat True))
  -- Immediate work always sorts at zero. Future work has a fixed first
  -- activation tick. All later changes are read from this run's schedule.
  let active = listToMaybe [if future then t else 0 |
         ((_,rs),(_,t,_,future)) <- zip timeline points, not (null rs)]
  pure ((rid,h,active),points)

installWork :: Connection -> Int64 -> K.StoredRun -> IO ()
installWork db a run = do
  ((rid,h,active),points) <- project False run
  one $ Q.execute db "INSERT INTO work VALUES(?,?,?,?) ON CONFLICT(aid,rid) \
    \DO UPDATE SET step=excluded.step,active=excluded.active" (a,rid,h,active)
  _ <- Q.execute db "DELETE FROM schedule WHERE aid=? AND rid=?" (a,rid)
  n <- Q.executeMany db "INSERT INTO schedule VALUES(?,?,?,?,?,?)"
       [(a,r,h,t,Q.Binary bytes,f) | (r,t,bytes,f) <- points]
  unless (n == fromIntegral (length points)) (stop Incomplete)

checkWork :: Bool -> Connection -> Int64 -> [K.StoredRun] -> IO ()
checkWork legacy db a runs =
  checkTimelines db a [(K.runHead r,if legacy then K.legacySchedule r else K.workSchedule r) | r<-runs]

checkTimelines :: Connection -> Int64 -> [(K.RunHead,[(Time,[Reason])])] -> IO ()
checkTimelines db a timelines = do
  expected <- mapM pointsOf timelines
  keys <- Q.query db "SELECT rid,step,active FROM work WHERE aid=? ORDER BY rid" (Only a)
  points <- Q.query db "SELECT rid,tick,reason,future FROM schedule WHERE aid=? ORDER BY rid,tick" (Only a)
  unless (sort (map fst expected) == keys && sort (concatMap snd expected) == points) (stop Corrupt)

type Candidate = (Int64,Int64,Int64,Maybe Int64,Maybe Bytes)
discoverPage :: PostgreSQL -> Maybe Cursor -> Natural -> IO (Either Failure Page)
discoverPage _ _ 0 = pure (Left InvalidPage)
discoverPage store cursor size = attempt $ do
  let K.Backend a e _ = backendOf store
      key = (a,e,incarnation store)
      tag = "postgres-work-2"
      limit = fromIntegral (min 1024 size) :: Int64
      ident = aid store
  parsed :: Maybe (Int64,Int64,Int64,Int64) <- case cursor of
    Nothing -> pure Nothing
    Just (Cursor f) -> case unframe tag f of
      Right (identity,t,r,end,through)
        | identity == key && t >= 0 && t <= end && r > 0 && through > 0 -> pure (Just (t,r,end,through))
      _ -> stop InvalidPage
  snapshot store $ \db floorTime _ -> do
    now <- sample store floorTime >>= number
    Only top <- Q.query db "SELECT coalesce(max(rid),0) FROM run WHERE aid=?" (Only ident) >>= single
    let (tick,rid,cutoff,high) = maybe (0,0,now,top) id parsed
    when (high > top || cutoff > now) (stop InvalidPage)
    -- Limit before the lateral seek. A late start behind a cutoff can
    -- produce an empty page with a continuation. Consumers must wrap.
    raw :: [Candidate] <- Q.query db
      "SELECT w.active,w.rid,w.step,r.step,s.reason FROM \
      \(SELECT * FROM work WHERE aid=? AND (active,rid)>(?,?) AND active<=? AND (active>? OR rid<=?) \
      \ORDER BY active,rid LIMIT ?) w LEFT JOIN run r USING(aid,rid) \
      \LEFT JOIN LATERAL (SELECT reason FROM schedule s WHERE s.aid=w.aid AND s.rid=w.rid \
      \AND s.step=w.step AND tick<=? ORDER BY tick DESC LIMIT 1) s ON true ORDER BY w.active,w.rid"
      (ident,tick,rid,cutoff,tick,high,limit+1,now)
    traceStep store (Candidates (length raw))
    let (selected,extra) = splitAt (fromIntegral limit) raw
        next = case (reverse selected,extra) of
          ((k,i,_,_,_):_,_:_) -> Just (Cursor (frame tag (key,k,i,cutoff,high)))
          _ -> Nothing
    hints <- fmap catMaybes $ mapM (\(_,i,h,current,body) -> if i > high then pure Nothing else do
      unless (Just h == current) (stop Incomplete)
      reasons <- maybe (stop Incomplete) unpack body
      r <- Run <$> natural i
      pure (if null reasons then Nothing else Just (Hint r reasons))) selected
    wake <- Q.query db "SELECT tick FROM schedule WHERE aid=? AND future AND tick>? ORDER BY tick LIMIT 1"
      (ident,now) >>= optional
    future <- traverse (natural . fromOnly) wake
    pure (Page hints next future)
