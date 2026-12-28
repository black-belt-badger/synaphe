-- Fixed data, independent of start/advance and the current approval definition.
module Golden (check) where

import qualified Approval as A
import qualified Authorization as Auth
import Harness (checked,require)
import Synaphe
import Synaphe.Deterministic

fixture :: A.Authorization -> History A.Publication A.Stage A.Event A.Action A.Fault A.Result
fixture grant = History (Definition "tools.approval" 8) rid 0 intent
  (Await A.Thinking [Request model optional (A.AskModel intent) (Before 10) (Within 10)])
  [ Turn 1 (At 0 (Claim (key model))) Continuing Nothing
  , Turn 2 (At 0 (BeginDispatch (key model) 1)) Continuing Nothing
  , Turn 3 (At 1 (Reply (key model) (A.Proposed p))) Continuing (Just (Right
      (Await (A.Reviewing p 6 Nothing) [Listen slot,After deadline 5,
       Request notice optional (A.Notify p 6) (Before 6) NoTimeout])))
  , Turn 4 (At 1 (Claim (key notice))) Continuing Nothing
  , Turn 5 (At 1 (BeginDispatch (key notice) 1)) Continuing Nothing
  , Turn 6 (At 5 (Signal (key slot) (A.Approved A.Owner p))) Continuing (Just (Right
      (Await (A.Authorized grant) [Clean (Detach notice), Clean (Disarm deadline),
       Request tool (Policy MustResolve NoRepeat) (A.RunTool grant) (Before 10) (Within 3)])))
  , Turn 7 (At 6 (Claim (key tool))) Continuing Nothing
  , Turn 8 (At 6 (BeginDispatch (key tool) 1)) Continuing Nothing
  ]
  where
    optional = Policy MayDetach NoRepeat
    intent = A.Publication 42 1 "draft-7"
    rid = RunId 7
    key = EffectId rid
    model = Label "model"
    notice = Label "notification"
    slot = Label "decision"
    tool = Label "tool"
    deadline = Label "deadline"
    p = A.Proposal 42 1 "publish" ["draft-7"]

check :: Either String ()
check = do
  grant <- checked (Auth.authorize 5 6 A.Owner A.example A.example)
  let h = fixture grant
  saved <- checked (restore A.workflow h)
  let run = snapshot saved
  require "Approval compatibility fixture" (history saved == h && null (ready run) &&
    A.validUntil grant == 10 && map fst (timers run) == [9] &&
    map snd (inFlight run) == [A.RunTool grant])
