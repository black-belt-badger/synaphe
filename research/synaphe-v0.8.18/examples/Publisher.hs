-- One trusted receiver namespace. The key is (call, revision). The full
-- proposal must match on every use. The simulator owns one authoritative ledger.
module Publisher
  ( Proposal(..), Ledger, empty, Proof, subject, Decision(..), decision
  , Observation(..), Problem(..), inspectKey, publish, refuseOrReport, writes
  ) where

import Authorization (Proposal(..))
import Publisher.Internal
