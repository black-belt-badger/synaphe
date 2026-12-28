-- | Local rollback-journal store. Retain the independent continuity file.
module Synaphe.Storage.SQLite
  ( SQLite, Clock(..), migrateWork, initialize, reopen, storage, advanceTo
  , ResumePoint, resumePoint, reopenRestored
  , submitDetailed, Incident(..), Cause(..), Phase(..), Proof(..), Advice(..)
  ) where
import Synaphe.Storage.SQLite.Internal
import Synaphe.Storage.SQLite.SQL
