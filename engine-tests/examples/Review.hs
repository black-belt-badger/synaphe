module Review (Review, waitingForHuman, approved, deadlineFirst, toolGrant) where

import qualified Approval as A
import Harness
import Synaphe.Deterministic

type Review = Session A.Publication A.Stage A.Event A.Action A.Fault A.Result

waitingForHuman :: Either String (EffectId,Review)
waitingForHuman = do
  session <- checked (start A.workflow (RunId 7) 0 A.draft)
  (model,ask,asked) <- dispatch 0 session
  require "Missing model request" (ask == A.AskModel A.draft)
  proposal <- respond 1 model A.fakeModel asked
  key <- only "decision slot" (listeners (snapshot proposal))
  (_,notice,waiting) <- dispatch 1 proposal
  require "Wrong notification" (notice == A.Notify A.example 6)
  pure (key,waiting)

toolGrant :: Review -> Either String A.Authorization
toolGrant s = case status (snapshot s) of
  Waiting (A.Authorized grant) -> Right grant
  _ -> Left "Expected authorized tool"

approved :: Either String (Attempt,Review)
approved = do
  (key,waiting) <- waitingForHuman
  accepted <- accept (At 5 (Signal key (A.Approved A.Owner A.example))) waiting
  grant <- toolGrant accepted
  (tool,action,running) <- dispatch 6 accepted
  require "Wrong tool" (action == A.RunTool grant && A.authorizedProposal grant == A.example)
  pure (tool,running)

deadlineFirst :: Either String Review
deadlineFirst = waitingForHuman >>= fireNext . snd
