module ApprovalSpec (tests) where

import Control.Monad (forM_, unless)
import qualified Approval as A
import qualified ApprovalDemo as D
import qualified Authorization as Auth
import qualified Publisher as P
import Cancellation (turn)
import StartDemo (ApprovalHost,editor,perform,right)
import Synaphe
import Synaphe.Deterministic
import Synaphe.Runtime
import Synaphe.Runtime.Simulation (simulateTimers, simulate)

check :: String -> Bool -> IO ()
check msg ok = unless ok (fail msg)

openReview :: IO (ApprovalHost,EffectId,EffectId)
openReview = do
  directory <- editor
  Created rid store <- startOrLoad directory 0 A.draft >>= right
  perform store (const (pure A.fakeModel))
  v <- readView store
  [slot] <- pure (listeners (inspect v))
  [(key,A.Notify p 5)] <- pure (ready (inspect v))
  check "slot and notification not installed together" (slot == EffectId rid (Label "decision") &&
    p == A.example && revision (inspect v) == 3 && map fst (timers (inspect v)) == [5,5])
  pure (store,slot,key)

-- Keep the original callback address. A stale notice cannot speak for the owner.
channels :: IO ()
channels = do
  (store,slot,key) <- openReview
  let approve = Signal slot (A.Approved A.Owner A.example)
      notify = A.Notification A.example A.NoticeSent
  Saved (Receipt _ Continuing (Just x)) <- turn store (Claim key)
  lease <- acquire store (Worker "notify") x 2 >>= right
  Recorded <- dispatch lease (const (pure Accepted))
  v <- readView store
  Left (Rejected A.Unexpected) <- pure (simulate v (Reply key (A.Approved A.Owner A.example)))
  Left (Rejected A.Unexpected) <- pure (simulate v (Signal slot notify))
  Left (Rejected A.Unauthorised) <- pure (simulate v (Signal slot (A.Denied A.Guest A.example)))
  Left (Rejected A.WrongProposal) <- pure (simulate v
    (Reply key (A.Notification (A.Proposal 42 2 "publish" ["other"]) A.NoticeSent)))
  Left RetryForbidden <- pure (simulate v (Retry x))
  pendingNotice <- right (simulate v (Reply key notify))
  pendingDecision <- right (simulate v approve)
  Saved (Receipt _ Continuing Nothing) <- commit pendingDecision
  Reload <- commit pendingNotice
  after <- readView store
  Left NotInFlight <- pure (simulate after (Reply key notify))
  Left Duplicate <- pure (simulate after approve)
  Left Conflict <- pure (simulate after (Signal slot (A.Denied A.Owner A.example)))
  check "late notice changed authorization" (lookup key (lifecycle (inspect after)) == Just Detached &&
    null (outbox after) && null (listeners (inspect after)))
  [(tool,A.RunTool grant)] <- ready . inspect <$> readView store
  check "widened tool policy" (requestContract tool (inspect after) ==
    Just (Policy MustResolve NoRepeat, Before 5) && A.authorizedProposal grant == A.example)

  (other,slot2,notice) <- openReview
  Saved (Receipt _ Continuing (Just y)) <- turn other (Claim notice)
  unused <- acquire other (Worker "notify") y 10 >>= right
  Saved (Receipt _ (Completed A.Declined) Nothing) <- turn other (Signal slot2 (A.Denied A.Owner A.example))
  NotStarted <- dispatch unused (const (fail "declined notification started"))
  check "denial produced work" . null . ready . inspect =<< readView other

-- An acknowledgement of delivery cannot approve the action. An owner
-- command prepared against the earlier view reloads and remains valid.
noticeFirst :: IO ()
noticeFirst = do
  (store,slot,key) <- openReview
  Saved (Receipt _ Continuing (Just x)) <- turn store (Claim key)
  lease <- acquire store (Worker "notice") x 5 >>= right
  Recorded <- dispatch lease (const (pure Accepted))
  let command = Signal slot (A.Approved A.Owner A.example)
  candidate <- readView store >>= right . flip simulate command
  Saved (Receipt _ Continuing Nothing) <- turn store (Reply key (A.Notification A.example A.NoticeSent))
  Reload <- commit candidate
  v <- readView store
  Waiting (A.Reviewing _ 5 (Just A.NoticeSent)) <- pure (status (inspect v))
  check "notification granted authority" (null (ready (inspect v)) && listeners (inspect v) == [slot])
  Saved (Receipt _ Continuing Nothing) <- turn store command
  Waiting (A.Authorized _) <- status . inspect <$> readView store
  pure ()

cutoffs :: IO ()
cutoffs = do
  -- With a queued notice, both the local alarm and its send cutoff are due.
  -- Try both orders at exactly 5. Neither permits a decision or a late send.
  forM_ [0,1] $ \i -> do
    (store,slot,k) <- openReview
    Saved (Receipt _ Continuing (Just x)) <- turn store (Claim k)
    lease <- acquire store (Worker "A") x 20 >>= right
    True <- tick store 5
    v <- readView store
    forM_ [A.Approved,A.Denied] $ \choose -> do
      Left (Rejected A.DecisionExpired) <- pure (simulate v (Signal slot (choose A.Owner A.example)))
      pure ()
    NotStarted <- dispatch lease (const (fail "late notice"))
    let (_,timer) = timers (inspect v) !! i
    Saved (Receipt _ (Completed A.ExpiredApproval) Nothing) <- turn store (Fire timer)
    check "cutoff left a job" . null . outbox =<< readView store

  -- A never-started model must not remain in Thinking forever.
  directory <- editor
  Created _ pending <- startOrLoad directory 0 A.draft >>= right
  [(model,_)] <- ready . inspect <$> readView pending
  Saved (Receipt _ Continuing (Just _)) <- turn pending (Claim model)
  True <- tick pending 100
  Right [Receipt 2 (Completed A.ModelUnavailable) Nothing] <- simulateTimers pending
  check "model queue expiry forgotten" . null . outbox =<< readView pending

receiver :: IO ()
receiver = do
  let p = A.example
  Left A.Unauthorised <- pure (Auth.authorize 2 5 A.Guest p p)
  Left A.DecisionExpired <- pure (Auth.authorize 5 5 A.Owner p p)
  Left A.WrongProposal <- pure (Auth.authorize 2 5 A.Owner p (A.Proposal 42 2 "publish" ["other"]))
  grant <- right (Auth.authorize 2 5 A.Owner p p)
  Left P.BeforeAuthorization <- pure (P.publish 1 grant P.empty)
  (paid,proof) <- right (P.publish 6 grant P.empty)
  (same,duplicate) <- right (P.publish 7 grant paid)
  check "late duplicate changed a publication" (same == paid && duplicate == proof && P.writes same == 1)
  (blocked,refusal) <- right (P.publish 7 grant P.empty)
  later <- right (Auth.authorize 8 12 A.Owner p p)
  (unchanged,again) <- right (P.publish 9 later blocked)
  check "expiry did not permanently exclude old intent" (P.decision refusal == P.Refused &&
    P.writes unchanged == 0 && unchanged == blocked && again == refusal)

tests :: IO ()
tests = do
  channels
  noticeFirst
  cutoffs
  receiver
  forM_ [(D.DashboardFirst,(A.Done,1)),(D.FailedNotice,(A.Done,1)),
         (D.NoDecision,(A.ExpiredApproval,0)),(D.StartTooLate,(A.AuthorizationExpired,0)),
         (D.PacketTooLate,(A.ExecutionExcluded,0)),(D.LateProof,(A.Done,1))] $ \(s,expected) -> do
    actual <- D.run s
    check (show (s,actual)) (actual == expected)
  putStrLn "Approval separation passed: channels, both cutoff orders, bounded grants, 6 replayed publisher schedules."
