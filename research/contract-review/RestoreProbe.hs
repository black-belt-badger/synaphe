module Main (main) where

import Control.Monad (unless)
import qualified Synaphe.Persistence as P
import Synaphe.Storage (Authority(..), Epoch(..), Failure(..))
import Synaphe.Storage.Backend (Backend(..))
import System.Directory (copyFile)
import System.Environment (getArgs)
import System.FilePath ((</>))

main :: IO ()
main = do
  [dir] <- getArgs
  let path = dir </> "authority.sqlite"
      backend = Backend (Authority "r3") (Epoch 1) []
      files = [path, path ++ ".continuity"]
      recover = P.reopenRestored path backend P.Manual
  Right db <- P.initialize path backend P.Manual
  Right previous <- P.resumePoint db
  mapM_ (\file -> copyFile file (file ++ ".old")) files
  Right () <- P.advanceTo db 8
  Right current <- P.resumePoint db
  unless (current /= previous) (fail "advance failed to change witness")
  Right _ <- recover (Just current)
  mapM_ (\file -> copyFile (file ++ ".old") file) files
  Right _ <- P.reopen path backend P.Manual
  Left Incomplete <- recover (Just current)
  Left Incomplete <- recover Nothing
  Right _ <- recover (Just previous)
  putStrLn "Rewound pair opens routinely. Current independent point refuses it. Co-rewound point accepts."
