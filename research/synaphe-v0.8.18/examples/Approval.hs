-- One authoritative decision slot per publication revision. A dashboard
-- can answer without waiting for the optional notification.
module Approval
  ( Publication(..), publicationKey, draft, Proposal(..), Reviewer(..), Action(..)
  , Notice(..), Event(..), Stage(..), Result(..), Fault(..), workflow, fakeModel, example
  , Authorization, authorizedProposal, issuedAt, validUntil, decisionSlot
  ) where

import Authorization
import Synaphe
import Numeric.Natural (Natural)
import Publisher hiding (Decision)

data Publication = Publication Integer Integer String deriving (Eq, Show)
publicationKey :: Publication -> (Integer,Integer)
publicationKey (Publication ident rev _) = (ident,rev)

draft :: Publication
draft = Publication 42 1 "draft-7"

data Action = AskModel Publication | Notify Proposal Time | RunTool Authorization deriving (Eq, Show)
data Notice = NoticeSent | NoticeFailed deriving (Eq, Show)
data Event = Proposed Proposal | Notification Proposal Notice
           | Approved Reviewer Proposal | Denied Reviewer Proposal
           | Reported Proof | Investigated Reviewer Observation deriving (Eq, Show)
data Stage = Thinking | Reviewing Proposal Time (Maybe Notice)
           | Authorized Authorization | Investigating Proposal Natural deriving (Eq, Show)
data Result = ModelUnavailable | ExpiredApproval | Declined | AuthorizationExpired
            | WithdrawnBeforeStart | Done | ExecutionExcluded deriving (Eq, Show)

example :: Proposal
example = Proposal 42 1 "publish" ["draft-7"]

fakeModel :: Event
fakeModel = Proposed example

notice, decisionSlot, deadline, tool :: Label
notice = Label "notification"
decisionSlot = Label "decision"
deadline = Label "deadline"
tool = Label "tool"

optional, required :: Policy
optional = Policy MayDetach NoRepeat
required = Policy MustResolve NoRepeat

workflow :: Workflow Publication Stage Event Action Fault Result
workflow = Workflow (Definition "tools.approval" 8) begin step validProof contract
  where
    contract (AskModel _) = optional
    contract (Notify _ _) = optional
    -- The ledger can deduplicate. The workflow deliberately forbids resend.
    contract (RunTool _) = Policy MustResolve SameOperationKey
    validProof (RunTool grant) (Reported proof) = subject proof == authorizedProposal grant
    validProof _ _ = False
    begin now request@(Publication ident rev target)
      | ident <= 0 || rev <= 0 || null target = Left WrongProposal
      | otherwise = Right (Await Thinking
          [Request (Label "model") optional (AskModel request) (Before (now+10)) (Within 10)])

step :: Transition Stage Event Action Fault Result
step _ Thinking (Expired _ (AskModel _)) = Right (Complete ModelUnavailable)
step _ Thinking (TimedOut _ (AskModel _)) = Right (Complete ModelUnavailable)
step t Thinking (Answer _ (AskModel (Publication ident rev target)) (Proposed p))
  | p /= Proposal ident rev "publish" [target] = Left WrongProposal
  | otherwise = Right (Await (Reviewing p due Nothing)
      [Listen decisionSlot, After deadline 5, Request notice optional (Notify p due) (Before due) NoTimeout])
  where due = t+5
step _ (Reviewing p due _) (Answer k (Notify q end) (Notification submitted result))
  | k == notice && p == q && p == submitted && end == due = Right (Await (Reviewing p due (Just result)) [])
  | otherwise = Left WrongProposal
step t (Reviewing p due _) (Signalled k event) | k == decisionSlot = case event of
  Approved who submitted -> do
    grant <- authorize t due who p submitted
    Right (Await (Authorized grant)
      [Clean (Detach notice), Clean (Disarm deadline),
       Request tool required (RunTool grant) (Before (validUntil grant)) (Within 3)])
  Denied who submitted -> do
    checkDecision t due who p submitted
    Right (Complete Declined)
  _ -> Left Unexpected
-- The queued notification and the decision alarm share an exclusive cutoff.
-- Either timer may fire first. Approval checks the same bound independently.
step _ (Reviewing _ _ _) (Alarm k) | k == deadline = Right (Complete ExpiredApproval)
step _ (Reviewing _ _ _) (Expired k (Notify _ _)) | k == notice = Right (Complete ExpiredApproval)
step _ (Authorized grant) (Cancelled k (RunTool g))
  | k == tool && grant == g = Right (Complete WithdrawnBeforeStart)
step _ (Authorized grant) (Expired k (RunTool g))
  | k == tool && grant == g = Right (Complete AuthorizationExpired)
step _ (Authorized grant) (TimedOut k (RunTool g))
  | k == tool && grant == g = investigate (authorizedProposal grant) 1
step _ (Investigating p n) (Signalled _ (Investigated who observation))
  | who /= Owner = Left Unauthorised
  | otherwise = case observation of
      NoRecordYet q | p == q -> investigate p (n+1)
      Final proof | subject proof == p ->
        Right (Finish (outcomeFor proof) [Settle tool (Reported proof)])
      _ -> Left WrongProposal
step _ (Authorized grant) (Answer _ (RunTool g) (Reported proof))
  | grant == g = settle (authorizedProposal grant) g proof
step _ (Investigating p _) (Answer _ (RunTool g) (Reported proof)) = settle p g proof
step _ _ _ = Left Unexpected

type Response = Either Fault (Decision Stage Event Action Result)

investigate :: Proposal -> Natural -> Response
investigate p n = Right (Await (Investigating p n) [Listen (Label ("evidence/" ++ show n))])

settle :: Proposal -> Authorization -> Proof -> Response
settle p g proof
  | p == authorizedProposal g && subject proof == p = Right (Complete (outcomeFor proof))
  | otherwise = Left WrongProposal

outcomeFor :: Proof -> Result
outcomeFor proof = case decision proof of
  Published -> Done
  Refused -> ExecutionExcluded
