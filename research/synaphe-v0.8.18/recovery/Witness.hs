{-# LANGUAGE OverloadedStrings #-}
-- A fenced, single-tenant effect owner. SQLite serializes controllers and
-- receivers. PostgreSQL holds the provider gate through its later commit.
module Witness (guarded) where

import Control.Exception (bracket)
import Control.Monad (unless, void, when)
import qualified Data.ByteString as BS
import qualified Database.PostgreSQL.Simple as Q
import Database.PostgreSQL.Simple.Types (Binary(..))
import qualified Database.SQLite.Simple as S
import Data.IORef (newIORef, readIORef, writeIORef)
import GHC.Clock (getMonotonicTimeNSec)
import System.Environment (getEnv, lookupEnv)
import System.Posix.Files (getFileStatus, isRegularFile)

type Evidence = (String, Maybe String, Maybe String)

evidence :: S.Connection -> IO Evidence
evidence db = do
  [row] <- S.query_ db "SELECT base,proof,digest FROM evidence"
  pure row

guarded :: Q.Connection -> String -> IO String -> String -> BS.ByteString -> IO a -> IO a
guarded c pin identity verb packet perform = do
  path <- getEnv "SYNAPHE_EFFECT_LEDGER"
  status <- getFileStatus path
  unless (isRegularFile status) (fail "provider witness unavailable")
  metrics <- lookupEnv "SYNAPHE_WITNESS_METRICS"
  bracket (S.open path) S.close $ \db -> do
    S.execute_ db "PRAGMA busy_timeout=10000"
    S.execute_ db "PRAGMA synchronous=FULL"
    released <- newIORef 0
    (value,begin,gateAt,readSize,writeSize) <- Q.withTransaction c $ do
      sample <- S.withImmediateTransaction db $ do
        start <- getMonotonicTimeNSec
        [S.Only source] <- S.query db
          "SELECT json_extract(state,'$.boot') FROM authority WHERE id=1 AND json_extract(state,'$.phase')='active' AND json_extract(state,'$.attempt_protocol')=18 AND json_extract(state,'$.pin')=?"
          (S.Only pin)
        void $ Q.execute_ c "SET LOCAL bytea_output=hex"
        gate <- Q.query c "SELECT id FROM effect_owner.authority WHERE boot=? AND token=? AND seal IS NULL FOR UPDATE" (source :: String,pin)
        unless (gate==[Q.Only (1::Int)]) (fail "effect owner is not current")
        locked <- getMonotonicTimeNSec
        boot <- identity
        unless (boot==source) (fail "effect owner is not current")
        (base,proof,digest) <- evidence db
        [Q.Only outcome] <- Q.query c "SELECT effect_owner.classify18(?::jsonb,?,?,?,?,?)"
          (base,proof,digest,source,pin,boot)
        prior <- case (outcome :: String,proof) of
          ("idle",Nothing) -> pure base
          (v,Just _) | v=="committed" || v=="aborted" -> do
            S.execute db "INSERT INTO resolutions SELECT attempt,? FROM pending" (S.Only v)
            (confirmed,Nothing,Nothing) <- evidence db
            pure confirmed
          _ -> fail "pending provider outcome or inventory unresolved"
        result <- perform
        proposal <- Q.query c "SELECT proof,digest FROM effect_owner.propose18(?::jsonb,?,?)"
          (prior,verb,Binary packet) :: IO [(String,String)]
        case proposal of
          [] -> pure ()
          [(body,hash)] -> do
            S.execute db "INSERT INTO pending(id,proof,digest) VALUES(1,?,?)" (body,hash)
            [S.Only unseen] <- S.query_ db "SELECT NOT EXISTS(SELECT 1 FROM resolutions JOIN pending USING(attempt))"
            unless unseen (fail "provider attempt already resolved")
          _ -> fail "ambiguous provider proposal"
        -- All fixture fields use ASCII. Count bytes crossing the SQLite
        -- boundary, including the second base read after a resolution.
        let readBytes = length base + maybe 0 ((+ length prior) . length) proof
            writeBytes = sum (map (length . fst) proposal)
        pure (result,start,locked,readBytes,writeBytes)
      getMonotonicTimeNSec >>= writeIORef released
      pure sample
    when (metrics==Just "1") $ do
      committed <- getMonotonicTimeNSec
      applied <- readIORef released
      putStrLn (unwords ["LOCK",if null verb then "read" else verb,show (applied-begin),
        show (committed-gateAt),show readSize,show writeSize])
    pure value
