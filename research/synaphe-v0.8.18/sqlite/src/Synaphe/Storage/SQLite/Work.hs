{-# LANGUAGE OverloadedStrings, ScopedTypeVariables #-}
-- The kernel computes a finite timeline of hints. Time passing requires
-- index seeks only, never a polling write or replay.
module Synaphe.Storage.SQLite.Work (installWork,checkWork,discoverPage) where

import Control.Monad (unless,when)
import Data.IORef (newIORef)
import Data.Int (Int64)
import Data.List (sort)
import Data.Maybe (catMaybes,listToMaybe)
import Database.SQLite.Simple (Connection, Only(..))
import qualified Database.SQLite.Simple as Q
import Numeric.Natural (Natural)
import Synaphe.Storage
import qualified Synaphe.Storage.Backend as K
import Synaphe.Storage.Program (frame,unframe)
import Synaphe.Storage.SQLite.SQL

type Summary = (Int64,Int64,Maybe Int64)
type Point = (Int64,Int64,Bytes,Int)
project :: Bool -> K.StoredRun -> IO (Summary,[Point])
project legacy run = do
  let K.RunHead (Run i) j = K.runHead run
      timeline = if legacy then K.legacySchedule run else K.workSchedule run
  rid <- number i
  h <- number j
  points <- mapM (\((tick,rs),future) -> do
    t <- number tick
    pure (rid,t,pack rs,future)) (zip timeline (0:repeat 1))
  -- Immediate work always sorts at zero. Future work has a fixed first
  -- activation tick. All later changes are read from this run's schedule.
  let active = listToMaybe [if future == 0 then 0 else t |
         ((_,rs),(_,t,_,future)) <- zip timeline points, not (null rs)]
  pure ((rid,h,active),points)

installWork :: Connection -> K.StoredRun -> IO ()
installWork db run = do
  (key@(rid,_,_),points) <- project False run
  Q.execute db "INSERT INTO work VALUES(?,?,?) ON CONFLICT(rid) DO UPDATE SET head=excluded.head,active=excluded.active" key
  Q.execute db "DELETE FROM schedule WHERE rid=?" (Only rid)
  Q.executeMany db "INSERT INTO schedule VALUES(?,?,?,?)" points

checkWork :: Bool -> Connection -> [K.StoredRun] -> IO ()
checkWork legacy db runs = do
  expected <- mapM (project legacy) runs
  keys <- Q.query_ db "SELECT rid,head,active FROM work ORDER BY rid"
  points <- Q.query_ db "SELECT rid,tick,reason,future FROM schedule ORDER BY rid,tick"
  unless (sort (map fst expected) == keys && sort (concatMap snd expected) == points) (stop Corrupt)

type Candidate = (Int64,Int64,Int64)
-- Separate range seeks avoid walking an entire group of tied deadlines.
-- Limit raw candidates before excluding late starts. An empty page can
-- carry a continuation. A finite sweep has a fixed clock cutoff and high ID.
seek :: Connection -> Int64 -> Int64 -> Int64 -> Int64 -> Int64 -> IO [Candidate]
seek db tick rid cutoff high n = do
  same <- Q.query db
    "SELECT active,rid,head FROM work INDEXED BY runnable WHERE active=? AND rid>? AND rid<=? ORDER BY rid LIMIT ?"
    (tick,rid,high,n)
  let remaining = n - fromIntegral (length same)
  later <- if remaining == 0 || tick == cutoff then pure [] else Q.query db
    "SELECT active,rid,head FROM work INDEXED BY runnable WHERE active>? AND active<=? ORDER BY active,rid LIMIT ?"
    (tick,cutoff,remaining)
  pure (same ++ later)

discoverPage :: SQLite -> Maybe Cursor -> Natural -> IO (Either Failure Page)
discoverPage _ _ 0 = pure (Left InvalidPage)
discoverPage store cursor size = attempt $ do
  let K.Backend a e _ = backendOf store
      key = (a,e,incarnation store)
      tag = "sqlite-work-3"
      limit = fromIntegral (min 1024 size)
  parsed <- case cursor of
    Nothing -> pure Nothing
    Just (Cursor f) -> case unframe tag f of
      Right (identity,t,r,end,through)
        | identity == key && t >= 0 && t <= end && r > 0 && through > 0 -> pure (Just (t,r,end,through))
      _ -> stop InvalidPage
  budget <- newIORef (retries store)
  snapshot store budget $ \db floorTime _ _ -> do
    now <- sample store floorTime >>= number
    Only top <- Q.query_ db "SELECT coalesce(max(rid),0) FROM runs" >>= single
    let (tick,rid,cutoff,high) = maybe (0,0,now,top) id parsed
    when (high > top || cutoff > now) (stop InvalidPage)
    raw <- seek db tick rid cutoff high (limit+1)
    traceStep store (Candidates (length raw))
    let (selected,extra) = splitAt (fromIntegral limit) raw
        next = case (reverse selected,extra) of
          ((k,i,_):_,_:_) -> Just (Cursor (frame tag (key,k,i,cutoff,high)))
          _ -> Nothing
    hints <- fmap catMaybes $ mapM (\(_,i,h) -> if i > high then pure Nothing else do
      (current,body) <- Q.query db
        "SELECT runs.head,schedule.reason FROM schedule JOIN runs USING(rid) WHERE schedule.rid=? AND tick<=? ORDER BY tick DESC LIMIT 1"
        (i,now) >>= single
      unless (h == current) (stop Incomplete)
      reasons <- unpack body
      r <- Run <$> natural i
      pure (if null reasons then Nothing else Just (Hint r reasons))) selected
    wake <- Q.query db
      "SELECT tick FROM schedule INDEXED BY wakeups WHERE future=1 AND tick>? ORDER BY tick LIMIT 1"
      (Only now) >>= optional
    future <- traverse (natural . fromOnly) wake
    pure (Page hints next future)
