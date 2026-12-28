-- | Test barriers inside real transactions. Never run application I/O here.
module Synaphe.Storage.PostgreSQL.Testing
  ( CheckpointStage(..), observePrefix, observeDetailed, CaptureStage(..), observeCapture, Boundary(..), migrateWorkWith, activateWith, checkActivationWith, submitWith, submitDiagnostic, submitMonitored, lose, Trace(..), instrument, withoutQueue, withoutReuse, retainsReplay, cacheUsage, cacheHeads, cacheEstimate, availableBytes, retainedBytes, testCache, testTiers, planLive, permitLive, auditSlot ) where
import qualified Synaphe.Storage.Backend as K
import Synaphe.Storage.PostgreSQL.Replay (availableBytes,retainedBytes)
import Synaphe.Storage.PostgreSQL.Independent (CheckpointStage(..),observePrefix,observeDetailed,CaptureStage(..),observeCapture)
import Data.IORef (readIORef)
import qualified Synaphe.Storage.PostgreSQL.Cache as Cache
import Synaphe.Storage.PostgreSQL.Maintenance (activateWith, checkActivationWith, VerifiedRestore(..), PreparedStop(..), Retained)
import Synaphe.Storage.PostgreSQL.Internal
import Synaphe.Storage.PostgreSQL.SQL

instrument :: PostgreSQL -> (Trace -> IO ()) -> PostgreSQL
instrument store f = store { traceStep = f }

-- For the paired benchmark. All PostgreSQL guards still run.
withoutQueue :: PostgreSQL -> PostgreSQL
withoutQueue store = store { queues = Nothing }

-- Force the full-replay control on the identical verified permit.
withoutReuse :: VerifiedRestore -> VerifiedRestore
withoutReuse (VerifiedRestore d b c r m _) = VerifiedRestore d b c r m Nothing

retainsReplay :: VerifiedRestore -> Bool
retainsReplay (VerifiedRestore _ _ _ _ _ cached) = maybe False (const True) cached

cacheHeads :: PostgreSQL -> IO [(K.RunHead,Integer)]
cacheHeads db = Cache.selectedHeads <$> readCache db

cacheUsage :: PostgreSQL -> IO (Int,Integer)
cacheUsage db = Cache.usage <$> readCache db

cacheEstimate :: PostgreSQL -> IO Integer
cacheEstimate db = Cache.estimated <$> readCache db

testCache :: Int -> Integer -> PostgreSQL -> IO PostgreSQL
testCache count bytes db = do
  fresh <- newCache (Cache.limited count bytes)
  pure db { cache = fresh }

testTiers :: Int -> Integer -> Integer -> PostgreSQL -> IO PostgreSQL
testTiers count bytes big db = do
  fresh <- newCache (Cache.tiered count bytes big)
  pure db { cache = fresh }

-- retainsReplay reports eligibility at creation. These inspect live roots.
live :: Retained -> IO Bool
live Nothing = pure False
live (Just ref) = maybe False (const True) <$> readIORef ref

planLive :: PreparedStop -> IO Bool
planLive (PreparedStop _ _ ref) = live ref

permitLive :: VerifiedRestore -> IO Bool
permitLive (VerifiedRestore _ _ _ _ _ ref) = live ref

auditSlot :: IO a -> IO a
auditSlot = withAudit
