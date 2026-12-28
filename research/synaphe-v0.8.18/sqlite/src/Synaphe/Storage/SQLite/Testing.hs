{-# LANGUAGE OverloadedStrings #-}
-- | Test-only instrumentation for the running SQLite driver.
module Synaphe.Storage.SQLite.Testing
  ( Boundary(..), migrateWorkWith, submitWith, submitDiagnostic, lose, Trace(..), instrument, limitRetries, abortReceipt ) where
import qualified Database.SQLite.Simple as Q
import Synaphe.Storage.SQLite.Internal
import Synaphe.Storage.SQLite.SQL

instrument :: SQLite -> (Trace -> IO ()) -> SQLite
instrument store f = store { traceStep = f }

limitRetries :: SQLite -> Int -> SQLite
limitRetries store n = store { retries = max 0 n }

abortReceipt :: SQLite -> SQLite
abortReceipt store = store { beforeInstall = inject }
  where
    inject db = Q.execute_ db
      "CREATE TEMP TRIGGER stop_receipt BEFORE INSERT ON main.operations BEGIN SELECT raise(ABORT,'cut'); END"
