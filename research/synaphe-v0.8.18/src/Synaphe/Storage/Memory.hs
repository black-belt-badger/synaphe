{-# LANGUAGE RankNTypes, DeriveGeneric, DeriveAnyClass #-}
-- | Reference driver. A single MVar serializes the authority. Only explicit
-- freeze transfers data to another process. No durability before export.
module Synaphe.Storage.Memory
  ( Memory, newMemory, storage, advanceTo, freeze, reopen, Cut(..), submitWith ) where

import Control.Concurrent.MVar
import Control.Exception (evaluate)
import Control.Monad (unless,foldM)
import Data.Binary (Binary, encode, decodeOrFail)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as B
import Data.Functor.Identity (Identity,runIdentity)
import Data.List (find)
import GHC.Generics (Generic)
import Numeric.Natural (Natural)
import Synaphe (Time)
import Synaphe.Storage
import Synaphe.Storage.Program (Program)
import Synaphe.Storage.Backend

data Archive = Archive String Natural Authority Epoch Time [BS.ByteString] deriving (Generic,Binary)
data Book = Book Time [StoredRun] [Record]
data Memory = Memory Backend (MVar (Maybe Book))

newMemory :: Authority -> Epoch -> [Program] -> IO Memory
newMemory a e ps = Memory (Backend a e ps) <$> newMVar (Just (Book 0 [] []))

-- The linear indexes are intentionally simple. No workflow decisions live here.
access :: Book -> Access Identity
access (Book t runs records) = Access
  { operationAt = \k -> pure (find ((== k) . recordId) records)
  , startAt = \k -> pure $ find (\(_,Start key _ _ _) -> key == k) starts
  , resourceTaken = \r -> pure (any (\(_,Start _ _ _ rs) -> r `elem` rs) starts)
  , messageAt = \k -> pure $ find (\(Envelope _ key _ _,_) -> key == k) (concatMap mailbox views)
  , runAt = \rid -> pure (find ((==rid) . runId . imageOf) runs)
  , allocate = pure (Run (fromIntegral (length runs)+1))
  , gateTime = pure t
  }
  where
    views = map imageOf runs
    starts = [(runId v,binding v) | v <- views]

install :: Book -> Record -> Maybe StoredRun -> Book
install (Book _ runs rows) row change = Book (recordTime row) updated (row:rows)
  where
    updated = case change of
      Nothing -> runs
      Just r -> r : filter ((/=runId (imageOf r)) . runId . imageOf) runs

advanceTo :: Memory -> Time -> IO (Either Failure ())
advanceTo (Memory _ lock) t = modifyMVar lock $ \live -> case live of
  Nothing -> pure (Nothing,Left Fenced)
  Just (Book before runs records)
    | t < before -> pure (live,Left ClockRegression)
    | otherwise -> t `seq` pure (Just (Book t runs records),Right ())

data Cut = Normal | LoseBefore | LoseAfter deriving (Eq,Show)

submitWith :: Memory -> Cut -> Request a -> IO (Write a)
submitWith (Memory backend lock) cut req = case prepare backend req of
  Left err -> pure (Aborted err)
  Right p -> modifyMVar lock $ \live -> case live of
    Nothing -> pure (Nothing,Aborted Fenced)
    Just book
      | cut == LoseBefore -> pure (live,InDoubt req)
      | otherwise -> do
          let reply current value = pure (current,if cut == LoseAfter then InDoubt req else value)
          case runIdentity (decide (access book) p) of
            Left err -> pure (live,Aborted err)
            Right Conflict -> reply live BindingConflict
            Right (Duplicate value) -> reply live (Replayed value)
            Right (CommitNeeded batch) -> do
              next <- evaluate (install book (record batch) (changedRun batch))
              reply (Just next) (Applied (answer batch))

storage :: Memory -> Storage IO
storage mem@(Memory backend lock) = Storage (submitWith mem Normal)
  (\q -> withBook (\book -> runIdentity (query backend (access book) q)))
  (\cursor size -> withBook (\(Book t runs _) -> scan backend t runs cursor size))
  where
    withBook :: (Book -> Either Failure x) -> IO (Either Failure x)
    withBook f = maybe (Left Fenced) f <$> readMVar lock

freeze :: Memory -> IO (Either Failure BS.ByteString)
freeze (Memory (Backend a e _) lock) = modifyMVar lock $ \live -> case live of
  Nothing -> pure (Nothing,Left Fenced)
  Just (Book t _ records) -> do
    bytes <- evaluate (B.toStrict (encode (Archive "synaphe" 2 a e t (map encodeRecord (reverse records)))))
    pure (Nothing,Right bytes)

reopen :: Authority -> Epoch -> [Program] -> BS.ByteString -> IO (Either Failure Memory)
reopen auth era programs bytes = case restoreBook of
  Left err -> pure (Left err)
  Right book -> Right . Memory backend <$> newMVar (Just book)
  where
    backend = Backend auth era programs
    -- Check the header before decoding a possibly unrelated record layout.
    restoreBook = case decodeOrFail (B.fromStrict bytes) of
      Right (_,_,(magic,version))
        | magic == ("synaphe" :: String) && version == (2 :: Natural) -> decodeBook
        | otherwise -> Left Incompatible
      _ -> Left Corrupt
    decodeBook = case decodeOrFail (B.fromStrict bytes) of
      Right (rest,_,archive@(Archive magic version a e t records))
        | magic /= "synaphe" || version /= 2 -> Left Incompatible
        | not (B.null rest) || B.toStrict (encode archive) /= bytes -> Left Corrupt
        | auth /= a || era /= e -> Left Fenced
        | otherwise -> do
            Book lastTime runs ledger <- foldM recover (Book 0 [] []) records
            unless (t >= lastTime) (Left Corrupt)
            pure (Book t runs ledger)
      _ -> Left Corrupt
    recover book@(Book previous _ _) bytes' = do
      row <- decodeRecord bytes'
      unless (previous <= recordTime row) (Left Corrupt)
      update <- runIdentity (replay backend (access book) row)
      pure (install book row update)
