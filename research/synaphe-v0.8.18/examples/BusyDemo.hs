-- Compare the same two earlier entries, two later arrivals and one start
-- opportunity as Busy.qnt. Work remains at the instant we observe the start.
module BusyDemo (demo, authorized, key, noise, schedule) where

import Control.Monad (unless)
import qualified Approval as A
import qualified InboxDemo as D
import StartDemo (ApprovalHost, right)
import Synaphe.Deterministic
import Synaphe.Runtime

key :: String -> MessageKey
key = MessageKey "press" "traffic"

noise :: EffectId -> Incoming A.Event
noise slot = SignalTo slot (A.Approved A.Owner A.example)

authorized :: IO (ApprovalHost,EffectId,EffectId)
authorized = do
  (_,s,slot) <- D.review
  Fresh _ <- admitSignal s D.decisionKey slot (A.Approved A.Owner A.example)
  Reached (Right _) <- driveUntil s 1 (Message D.decisionKey)
  [(k,A.RunTool _)] <- ready . inspect <$> readView s
  pure (s,slot,k)

schedule :: Bool -> IO (String,Int)
schedule stop = do
  (s,slot,k) <- authorized
  let append n = admit s (key n) (noise slot)
  Fresh _ <- append "one"
  Fresh _ <- admit s (key "two") (if stop then CancelRequest k else noise slot)
  Right cut <- requestDispatch s KeepOpen k 1
  Just (_,first) <- readView s >>= right . nextTurn
  Fresh _ <- append "three"
  Skipped Duplicate <- commit first
  Just (_,second) <- readView s >>= right . nextTurn
  unless stop $ do
    Fresh _ <- append "four"
    Right same <- requestDispatch s KeepOpen k 1
    unless (same == cut) (fail "reservation moved behind new arrivals")
  answer <- commit second
  phase <- if stop then do
      Saved (Receipt _ (Completed A.WithdrawnBeforeStart) _) <- pure answer
      Nothing <- opportunity <$> readView s
      Processed _ (Right _) <- admit s (key "two") (CancelRequest k)
      pure "Withdrawn"
    else do
      Skipped Duplicate <- pure answer
      DispatchReady target <- driveOne s
      NeedsDispatch target' <- driveUntil s 4 (Message (key "three"))
      unless (target == k && target' == k) (fail "wrong dispatch target")
      Saved (Receipt _ _ (Just x)) <- D.control s (Claim k)
      lease <- acquire s (Worker "Alice") x 2 >>= right
      Recorded <- dispatch lease (const (pure Accepted))
      NotStarted <- dispatch lease (const (fail "duplicate start"))
      [(started,_)] <- inFlight . inspect <$> readView s
      unless (started == x) (fail "wrong attempt started")
      pure "Started"
  tailStates <- mapM (readMessage s . key) ["three","four"]
  pure (phase,length [() | MessagePending _ <- tailStates])

demo :: IO ()
demo = do
  let showRun name (phase,n) = putStrLn ("Busy " ++ name ++ "  " ++ phase ++ " " ++ show n)
  schedule False >>= showRun "Ordered"
  schedule True >>= showRun "Stop"
