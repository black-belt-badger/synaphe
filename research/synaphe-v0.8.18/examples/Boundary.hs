-- | A counterexample at the host boundary, not a workflow guarantee.
-- Both workers read the same immutable prefix before either publishes.
module Boundary (claimRace) where

import qualified Approval as A
import Harness
import Review (waitingForHuman,toolGrant)
import Synaphe.Deterministic

-- Counts candidate handoffs, distinct attempt keys and successful claims
-- under an illustrative atomic compare-and-set. No tool is called.
claimRace :: Either String (Int,Int,Int)
claimRace = do
  (human,waiting) <- waitingForHuman
  approved <- accept (At 5 (Signal human (A.Approved A.Owner A.example))) waiting
  grant <- toolGrant approved
  let readVersion = revision (snapshot approved)
      propose session = do
        (key,_) <- only "tool" (ready (snapshot session))
        (next,identifier) <- checked (advance session (At 6 (Claim key)))
        (attempt,action) <- only "claimed" (pendingDispatch (snapshot next))
        require "Missing claim" (identifier == Just attempt)
        require "Expected approved tool" (action == A.RunTool grant)
        pure (revision (snapshot session),attempt,revision (snapshot next))
  first@(_,x,_) <- propose approved
  second@(_,y,_) <- propose =<< checked (restore A.workflow (history approved))
  let commit (current,count) (expected,_,next)
        | expected == current && next == current+1 = (next,count+1)
        | otherwise = (current,count)
      commits = snd (foldl commit (readVersion,0) [first,second])
  require "Worker boundary changed" (x == y && commits == 1)
  pure (length [first,second],if x == y then 1 else 2,commits)
