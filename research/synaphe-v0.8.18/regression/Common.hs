{-# LANGUAGE OverloadedStrings #-}
module Common where
import Control.Monad (unless)
import qualified Synaphe as S
import Synaphe.Storage
import Synaphe.Storage.Backend (Backend(..))
import Synaphe.Storage.Conformance (fixture)
import Synaphe.Storage.Program
import Synaphe.Storage.PostgreSQL

owner :: Authority
owner = Authority "review081"
era :: Epoch
era = Epoch 1
cfg :: Backend
cfg = Backend owner era [Program fixture]
req :: String -> Command a -> Request a
req = Request owner era . OpId
write :: PostgreSQL -> String -> Command a -> IO a
write db key cmd = do
  res <- submit (storage db) (req key cmd)
  case res of
    Applied value -> pure value
    Aborted f -> fail ("aborted "++key++" "++show f)
    _ -> fail key
get :: PostgreSQL -> Query a -> IO a
get db q = do
  Right (Found value) <- observe (storage db) q
  pure value
new :: IO PostgreSQL
new = do
  Right () <- installSchema ""
  Right db <- initialize "" cfg Manual 8
  pure db
fresh :: IO PostgreSQL
fresh = reopen "" cfg Manual >>= either (fail . show) pure
createRun :: PostgreSQL -> Int -> IO ()
createRun db i = do
  Created r <- write db ("start/"++show i) (StartOrLoad (identify fixture (fromIntegral i+100)))
  unless (r==Run (fromIntegral i)) (fail "test run allocation")
message :: Run -> String -> Bool -> String -> Envelope
message r key body label = Envelope r (Message "test" "owner" key)
  (LiveSignal (S.Label label)) (putEvent fixture body)
