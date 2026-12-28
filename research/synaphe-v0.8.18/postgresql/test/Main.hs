{-# LANGUAGE RankNTypes, OverloadedStrings #-}
module Main (main) where

import Control.Exception (finally)
import Data.IORef
import qualified Data.ByteString.Char8 as B
import System.Environment (getEnv)
import Synaphe.Storage.Backend (Backend(..))
import Synaphe.Storage.Conformance
import Synaphe.Storage.PostgreSQL
import Synaphe.Storage.PostgreSQL.Testing

-- The supervisor provisions a fresh empty database for each law group.
factory :: Int -> IORef Int -> Factory
factory k ref a e ps use = do
  n <- atomicModifyIORef' ref (\i -> (i+1,i))
  let dsn = B.pack ("dbname=law_" ++ show k ++ "_" ++ show n)
      config = Backend a e ps
  Right () <- installSchema dsn
  Right db <- initialize dsn config Manual k
  handles <- newIORef [db]
  let advance store t = do
        result <- advanceTo store t
        case result of
          Right () -> pure (Right ())
          Left (AdminRejected incident) -> pure (Left (cause incident))
          Left (CheckPostcondition incident) -> fail (show incident)
      driver store = Driver (storage store) (advance store) (lose store) $ do
        close store
        Right fresh <- reopen dsn config Manual
        modifyIORef' handles (fresh:)
        pure (driver fresh)
  use (driver db) `finally` (readIORef handles >>= mapM_ close)

main :: IO ()
main = do
  k <- read <$> getEnv "SYNAPHE_TEST_JOURNALS"
  putStrLn ("PostgreSQL journals = " ++ show k)
  ref <- newIORef 1
  conformance (factory k ref)
