module Main (main) where

import Control.Monad (unless)
import Synaphe
import Synaphe.Deterministic

data Action = ReadDraft deriving (Eq, Show)
data Event = Draft String | Approve | Refuse deriving (Eq, Show)
data Stage = Reading | Reviewing String deriving (Eq, Show)

review :: Workflow () Stage Event Action String Bool
review = Workflow (Definition "draft-review" 1) begin step noSettlement (const policy)
  where
    policy = Policy MustResolve NoRepeat
    begin _ () = Right (Await Reading [send (Label "draft") policy ReadDraft])
    step _ Reading (Answer _ ReadDraft (Draft title)) =
      Right (Await (Reviewing title) [Listen (Label "reviewer")])
    step _ (Reviewing _) (Signalled _ Approve) = Right (Complete True)
    step _ (Reviewing _) (Signalled _ Refuse) = Right (Complete False)
    step _ _ _ = Left "unexpected review event"

checked :: Show err => Either err a -> IO a
checked = either (fail . show) pure

interpret :: Action -> IO Event
interpret ReadDraft = putStrLn "Read draft" >> pure (Draft "Room booking")

main :: IO ()
main = do
  started <- checked (start review (RunId 1) 0 ())
  [(key, action)] <- pure (ready (snapshot started))
  (claimed, Just attempt) <- checked (advance started (At 0 (Claim key)))
  (sending, _) <- checked (advance claimed (At 0 (BeginDispatch key (attemptNumber attempt))))
  draft <- interpret action
  (waiting, _) <- checked (advance sending (At 1 (Reply key draft)))
  restored <- checked (restore review (history waiting))
  unless (snapshot restored == snapshot waiting) (fail "review replay diverged")
  [slot] <- pure (listeners (snapshot restored))
  let decide event = advance restored (At 2 (Signal slot event))
  (approved, _) <- checked (decide Approve)
  (refused, _) <- checked (decide Refuse)
  unless (status (snapshot approved) == Finished True &&
          status (snapshot refused) == Finished False &&
          null (ready (snapshot refused))) (fail "unexpected decision")
  case advance approved (At 2 (Signal slot Approve)) of
    Left Duplicate -> putStrLn "Review restored. Approval, refusal and duplicate checked."
    _ -> fail "duplicate approval accepted"
