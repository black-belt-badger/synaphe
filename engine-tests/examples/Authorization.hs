-- Pure application policy shared by the workflow and the mock publisher.
-- Principal authentication and a common trusted clock are host assumptions.
module Authorization
  ( Proposal(..), Reviewer(..), Fault(..), Authorization, checkDecision
  , authorize, authorizedProposal, issuedAt, validUntil
  ) where

import Authorization.Internal
