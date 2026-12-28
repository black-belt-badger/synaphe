-- | Trusted, single-primary host. Close the handle after quiescing its users.
module Synaphe.Storage.PostgreSQL
  ( PostgreSQL, Clock(..), migrateWork, installSchema, initialize, reopen, reopenWithCache, reopenWithHints, reopenWithSharedCache, configureRecovery, configureRecoveryWithReserve, close, storage, advanceTo
  , CachePlacement(..), cachePlacement
  , AdminFailure(..), checkSchema, checkInitialized, clockAtLeast
  , RetryBudget(..), defaultBudget, withBudget, submitReport, Report(..), Contention(..), End(..)
  , Manifest, Deployment(..), restoreManifest, readManifest, manifestBytes, adoptLegacy, adoptOffline
  , PreparedStop, prepareStop, prepareStopWithBudget, takeOfflinePrepared
  , installHandover, checkHandover, takeOffline, isolateRestored, VerifiedRestore, verifyOffline, verifyOfflineWithBudget
  , inspectActivation, ActivationEvidence(..), checkReady
  , ActivationId(..), ServingLifetime, ActivationStatus(..), activate, checkActivation, openActivated, openActivatedWithCache, openActivatedWithHints, openActivatedWithSharedCache
  , ResumePoint, resumePoint, reopenAtPoint, submitDetailed, Incident(..), Phase(..), Proof(..)
  ) where
import Synaphe.Storage.PostgreSQL.Internal
import Synaphe.Storage.PostgreSQL.Lineage
import Synaphe.Storage.PostgreSQL.SQL
import Synaphe.Storage.PostgreSQL.Policy
import Synaphe.Storage.PostgreSQL.Maintenance
