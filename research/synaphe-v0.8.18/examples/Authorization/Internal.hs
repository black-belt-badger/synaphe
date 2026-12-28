-- Private to the trusted demo host and its restart codecs.
module Authorization.Internal where


import Numeric.Natural (Natural)

data Proposal = Proposal Integer Integer String [String] deriving (Eq, Show)
data Reviewer = Owner | Guest deriving (Eq, Show)
data Fault = WrongProposal | Unauthorised | DecisionExpired | Unexpected deriving (Eq, Show)

-- Positional fields keep issuance and expiry out of record-update syntax.
data Authorization = Authorization Proposal Natural Natural deriving (Eq, Show)

authorizedProposal :: Authorization -> Proposal
authorizedProposal (Authorization p _ _) = p

issuedAt, validUntil :: Authorization -> Natural
issuedAt (Authorization _ t _) = t
validUntil (Authorization _ _ t) = t

checkDecision :: Natural -> Natural -> Reviewer -> Proposal -> Proposal -> Either Fault ()
checkDecision now deadline who expected submitted
  | who /= Owner = Left Unauthorised
  | expected /= submitted = Left WrongProposal
  | now >= deadline = Left DecisionExpired
  | otherwise = Right ()

-- The caller supplies the pinned proposal, the trusted time and review cutoff.
-- The reviewer cannot pick the grant lifetime.
authorize :: Natural -> Natural -> Reviewer -> Proposal -> Proposal -> Either Fault Authorization
authorize now deadline who expected submitted = do
  checkDecision now deadline who expected submitted
  pure (Authorization expected now (now+5))
