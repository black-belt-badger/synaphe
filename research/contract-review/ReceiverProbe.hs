{-# LANGUAGE OverloadedStrings #-}
module Main (main) where

import qualified Bulletin as B
import Control.Exception (IOException, try)
import Control.Monad (unless)
import Data.List (isInfixOf)
import qualified Database.SQLite.Simple as Q
import System.Environment (getArgs)

main :: IO ()
main = do
  [dir] <- getArgs
  B.create dir
  B.withBulletin dir $ \db -> do
    let draft = (1,"S1","provisional")
    B.requireReviewer db "editor"
    Q.execute_ db "DELETE FROM permissions WHERE actor='editor'"
    result <- try (B.commitCorrection db "editor" "publish" draft) :: IO (Either IOException String)
    case result of
      Left err ->
        unless ("unauthorized reviewer" `isInfixOf` show err) (fail (show err))
      _ -> fail "revoked reviewer was accepted"
    1 <- B.current db
    Nothing <- B.receipt db "publish" draft
    -- Broken receiver trusts the preflight approval.
    Q.execute_ db "INSERT INTO revisions VALUES (2,'provisional','early-only','S1')"
    2 <- B.current db
    putStrLn "Revoked reviewer: transaction recheck 0 writes; preflight-only control 1 write."
