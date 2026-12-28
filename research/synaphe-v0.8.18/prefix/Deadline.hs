{-# LANGUAGE OverloadedStrings #-}
module Deadline where
import qualified Main as Cuts
import qualified Data.ByteString as B
import Codecs (businessRegistrations)
import Control.Monad (unless)
import Synaphe.Storage.PostgreSQL
import qualified Synaphe.Storage.PostgreSQL.Shadow as Sh
import System.Environment (getArgs)

main :: IO ()
main = do
  [scenario,stamp] <- getArgs
  let release = Deployment "demo-v1"
      req = Sh.PrefixRequest Cuts.owner Cuts.era release "business/1" businessRegistrations Sh.Original Nothing
      compareRuns n = do
        Right p <- Sh.readPin <$> B.readFile "cut.pin"
        Right (Sh.PrefixReport (Sh.PrefixAgrees 1 9 actual) Nothing (Just preview@(Sh.CacheMatched 1 bytes charge))) <-
          Sh.inspectPrefix (1024*1024*1024) (Just n) "" Manual req "dbname=shadow" p
        unless (actual==n && bytes>0 && charge>=8*bytes) (fail "deadline mismatch")
        putStrLn ("MATCH deadline "++stamp++" suffix "++show n++" "++show preview)
      extra = if stamp=="4" then 2 else 1
  case scenario of
    "capture" -> do
      Cuts.seed (read stamp)
      Right () <- Sh.installShadow "dbname=shadow"
      Right p <- Sh.capturePrefix "" Manual req "dbname=shadow"
      B.writeFile "cut.pin" (Sh.pinBytes p)
    "continue" -> do
      compareRuns 0
      Cuts.resume (read stamp)
      compareRuns extra
    "recheck" -> compareRuns extra
    _ -> fail "arguments"
