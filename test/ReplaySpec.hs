module ReplaySpec (spec) where

import Test.Hspec (Spec, describe, it)
import Test.QuickCheck (property)

-- An additive ledger is a test fixture for deterministic replay.
spec :: Spec
spec = describe "replaying a pure ledger from a checkpoint" $
  it "matches replay from the beginning for every split" $
    property replayFromCheckpoint

replayFromCheckpoint :: [Integer] -> [Integer] -> Bool
replayFromCheckpoint before after =
  foldl (+) (sum before) after == sum (before ++ after)
