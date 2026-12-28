-- Private to the trusted demo host and its restart codecs.
module Publisher.Internal where


import Authorization
import Numeric.Natural (Natural)

data Decision = Published | Refused deriving (Eq, Show)
data Proof = Proof Proposal Decision deriving (Eq, Show)
data Observation = NoRecordYet Proposal | Final Proof deriving (Eq, Show)
data Problem = DifferentIntent | BeforeAuthorization deriving (Eq, Show)
data Ledger = Ledger [Proof] Int deriving (Eq, Show)

subject :: Proof -> Proposal
subject (Proof p _) = p
decision :: Proof -> Decision
decision (Proof _ d) = d
empty :: Ledger
empty = Ledger [] 0
writes :: Ledger -> Int
writes (Ledger _ n) = n

key :: Proposal -> (Integer,Integer)
key (Proposal call revision _ _) = (call,revision)

inspectKey :: Proposal -> Ledger -> Either Problem Observation
inspectKey p (Ledger entries _) =
  case [r | r <- entries, key (subject r) == key p] of
    [] -> Right (NoRecordYet p)
    r:_ | subject r == p -> Right (Final r)
        | otherwise -> Left DifferentIntent

-- One transition per key. A production receiver must make the actual write
-- and this decision indivisible. A local marker before a remote call is unsafe.
decide :: Decision -> Proposal -> Ledger -> Either Problem (Ledger,Proof)
decide wanted p ledger@(Ledger entries n) = do
  observation <- inspectKey p ledger
  case observation of
    Final old -> Right (ledger,old)
    NoRecordYet _ ->
      let proof = Proof p wanted
          count = if wanted == Published then n+1 else n
      in Right (Ledger (proof:entries) count,proof)

-- Use receiver time at application, even if the worker started earlier.
-- An existing terminal decision wins. A first expired arrival permanently
-- excludes this operation, including any delayed copy.
publish :: Natural -> Authorization -> Ledger -> Either Problem (Ledger,Proof)
publish now grant ledger
  | now < issuedAt grant = Left BeforeAuthorization
  | otherwise = decide outcome (authorizedProposal grant) ledger
  where outcome = if now < validUntil grant then Published else Refused

refuseOrReport :: Proposal -> Ledger -> Either Problem (Ledger,Proof)
refuseOrReport = decide Refused
