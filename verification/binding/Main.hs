module Main (main) where

import Data.IORef
import Replay
import qualified Synaphe.Storage.Memory as M
import qualified Synaphe.Storage.SQLite as Q
import Synaphe.Storage.Backend (Backend(..))
import System.Environment (getArgs)

main :: IO ()
main = do
  [fixture,file] <- getArgs
  mem <- M.newMemory owner era programs >>= newIORef
  let reopen = do
        Right bytes <- readIORef mem >>= M.freeze
        Right fresh <- M.reopen owner era programs bytes
        writeIORef mem fresh
        pure (M.storage fresh)
  check fixture (M.storage <$> readIORef mem) reopen
  let backend = Backend owner era programs
      port action = either (fail . show) (pure . Q.storage) =<< action file backend Q.Manual
  check fixture (port Q.initialize) (port Q.reopen)
