module SendProposal where
import Synaphe.Runtime
tooSoon :: Proposal err r -> IO Outcome
tooSoon p = dispatch p (const (pure Accepted))
