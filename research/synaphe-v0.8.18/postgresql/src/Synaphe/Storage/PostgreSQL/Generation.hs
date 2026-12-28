{-# LANGUAGE OverloadedStrings #-}
-- Shared immutable storage. The two formats have distinct domain tags.
module Synaphe.Storage.PostgreSQL.Generation where
import Control.Exception (bracket)
import Control.Monad (replicateM,unless,when)
import qualified Data.ByteString as B
import qualified Data.ByteString.Lazy as BL
import Data.Binary (Binary,encode,get)
import Data.Binary.Get (Get,getInt64be,runGetOrFail)
import qualified Database.PostgreSQL.Simple as Q
import qualified Database.PostgreSQL.Simple.Internal as Driver
import qualified Database.PostgreSQL.LibPQ as PQ
import Database.PostgreSQL.Simple (Only(..))
import Synaphe.Storage
import Synaphe.Storage.PostgreSQL.Lineage
import Synaphe.Storage.PostgreSQL.SQL

-- This reference belongs in independent host custody. Never select "latest"
-- by consulting the installation being checked.
newtype ShadowPin = Pin Bytes deriving Eq
pinBytes :: ShadowPin -> Bytes
pinBytes (Pin k) = k

readPin :: Bytes -> Either Failure ShadowPin
readPin bytes | B.length bytes==32 = Right (Pin bytes)
              | otherwise = Left Incompatible

type Payload = (Bytes,Bytes,Bytes,[(Run,Fence)],[(Run,Fence)],[Bytes],[Bytes])

publish :: Bytes -> Payload -> IO ShadowPin
publish destination payload = do
    let raw = BL.toStrict (BL.take (64*1024*1024+1) (encode payload))
        key = digest raw
    when (B.length raw>64*1024*1024) (stop Exhausted)
    -- Atomic insertion, read-back and idempotent retry. No overwrite of
    -- a known generation, even when a prior publication reply was lost.
    bracket (connect destination) Q.close $ \c -> do
      exec c "BEGIN"
      Only True <- Q.query_ c "SELECT current_setting('fsync')='on' AND current_setting('synchronous_commit')='on'" >>= single
      -- Binary parameters avoid materializing a second, hex-escaped SQL string.
      let statement="INSERT INTO synaphe_shadow.generation(pin,payload) VALUES($1::bytea,$2::bytea) ON CONFLICT(pin) DO NOTHING"
          parameter b=Just (PQ.Oid 17,b,PQ.Binary)
      result <- Driver.withConnection c $ \conn ->
        PQ.execParams conn statement [parameter key,parameter raw] PQ.Binary >>=
          maybe (Driver.throwLibPQError conn statement) pure
      _ <- Driver.finishExecute c "INSERT INTO synaphe_shadow.generation" result
      verifyStored c key raw
      commit <- Driver.exec c "COMMIT"
      _ <- Driver.finishExecute c "COMMIT" commit
      confirmed <- PQ.cmdStatus commit
      unless (confirmed==Just "COMMIT") (stop Unavailable)
    pure (Pin key)

-- Lock the immutable row across length and all slices, including a retry
-- on a conflicting pin. Logical bytea offsets count bytes from one.
verifyStored :: Q.Connection -> Bytes -> Bytes -> IO ()
verifyStored c key raw = do
  Only bytes <- Q.query c "SELECT octet_length(payload) FROM synaphe_shadow.generation WHERE pin=? FOR SHARE"
                   (Only (Q.Binary key)) >>= single
  unless (bytes==B.length raw) (stop Corrupt)
  let loop offset = when (offset<bytes) $ do
        let count=min (1024*1024) (bytes-offset)
        Only part <- Q.query c "SELECT substring(payload FROM ? FOR ?) FROM synaphe_shadow.generation WHERE pin=?"
                      (offset+1,count,Q.Binary key) >>= single
        unless (part==B.take count (B.drop offset raw)) (stop Corrupt)
        loop (offset+count)
  loop 0

-- Size and fetch share a read-only snapshot. Never materialize the value
-- to learn its size. Charge space for transfer, decoding and re-encoding.
type Header = (Bytes,Bytes,Bytes)

-- The existing canonical encoding starts with three length-prefixed fields.
-- A preview can only decline a read. The full value must still match the pin,
-- be canonical and have exactly this header.
loadWithin :: Integer -> (Header -> IO ()) -> Q.Connection -> Bytes -> IO Payload
loadWithin allowance preflight c key = do
  exec c "BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY"
  Only size <- Q.query c "SELECT octet_length(payload) FROM synaphe_shadow.generation WHERE pin=?"
    (Only (Q.Binary key)) >>= single
  when ((size::Int)>67108864 || 16*toInteger size>allowance) (stop Exhausted)
  let readFields n = do
        Only part <- Q.query c "SELECT substring(payload FROM 1 FOR ?) FROM synaphe_shadow.generation WHERE pin=?"
          (min n size,Q.Binary key) >>= single
        case runGetOrFail get (BL.fromStrict part) of
          Right (_,_,fields) -> pure fields
          Left _ | n>=size -> stop Corrupt
                 | n>=65536 -> stop Exhausted
                 | otherwise -> readFields (4*n)
  fields <- readFields 1024
  preflight fields
  Only bytes <- Q.query c "SELECT payload FROM synaphe_shadow.generation WHERE pin=? AND octet_length(payload)=?"
    (Q.Binary key,size) >>= single
  unless (B.length bytes==size && digest bytes==key) (stop Corrupt)
  exec c "COMMIT"
  case runGetOrFail payload (BL.fromStrict bytes) of
    Right (rest,_,value@(tag,codec,point,_,_,_,_))
      | BL.null rest && fields==(tag,codec,point) && encode value==BL.fromStrict bytes -> pure value
    _ -> stop Corrupt
  where
    payload :: Get Payload
    payload = (,,,,,,) <$> get <*> get <*> get <*> bounded <*> bounded <*> bounded <*> bounded
    bounded :: Binary a => Get [a]
    bounded = do
      n <- getInt64be
      when (n<0 || n>65536) (fail "generation count")
      replicateM (fromIntegral n) get
