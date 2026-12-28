module InboxSpec (tests) where

import Control.Monad (forM_, replicateM_, unless, void)
import qualified Approval as A
import qualified Saga as S
import qualified InboxDemo as D
import StartDemo (right)
import StartSpec (race)
import Synaphe
import Synaphe.Deterministic
import Synaphe.Runtime

check :: String -> Bool -> IO ()
check msg ok = unless ok (fail msg)

key :: String -> MessageKey
key = MessageKey "press" "dashboard"

yes, no :: EffectId -> Incoming A.Event
yes slot = SignalTo slot (A.Approved A.Owner A.example)
no slot = SignalTo slot (A.Denied A.Owner A.example)

-- Bare IDs, matching by content, unchecked binding and acknowledgement
-- before insertion each produce a distinct observable failure here.
identity :: IO ()
identity = do
  (registry,store,slot@(EffectId rid _)) <- D.review
  let k = D.decisionKey
      msg = yes slot
      another = A.Publication 43 1 "draft-8"
  Created otherId other <- startOrLoad registry 0 another >>= right
  let otherSlot = EffectId otherId A.decisionSlot
  WrongRun <- admit other k msg
  Inactive <- driveUntil other 20 (Message k)
  True <- tick store 4
  -- Lose the acknowledgement, discard the worker and re-open the run.
  void (admit store k msg)
  Loaded _ again <- startOrLoad registry 99 A.draft >>= right
  PendingAt (Position 4 2) <- admit again k msg
  KeyConflict <- admit again k (no slot)
  KeyConflict <- admit again k (yes (EffectId rid (Label "other")))
  KeyConflict <- admit again k (ReplyTo slot (A.Approved A.Owner A.example))
  KeyConflict <- admit other k (yes otherSlot)
  Fresh (Position 4 3) <- admit again (key "8") msg
  Fresh (Position 4 4) <- admit again (MessageKey "press" "delegate" "7") msg
  Fresh (Position 4 5) <- admit again (MessageKey "other" "dashboard" "7") msg
  Right ((Message first,Right receipt):remaining) <- D.drainFixture again
  check "message identity confused with listener identity"
    (first == k && receipt == Receipt 4 Continuing Nothing && length remaining == 3 &&
     all ((== Left Duplicate) . snd) remaining)
  Processed (Position 4 2) (Right original) <- admit again k msg
  Processed (Position 4 3) (Left Duplicate) <- admit again (key "8") msg
  KeyConflict <- admit again k (no slot)
  KeyConflict <- admit other k (yes otherSlot)
  Nothing <- lookupReceipt other (Message k)
  check "caller got current state instead of saved receipt" (original == receipt)
  Right [] <- D.drainFixture store
  check "duplicate changed revision" . (==4) . revision . inspect =<< readView store

-- Race for the binding itself, including identical source IDs across runs.
competingRuns :: IO ()
competingRuns = do
  (registry,one,slot) <- D.review
  Created otherId two <- startOrLoad registry 0 (A.Publication 43 1 "draft-8") >>= right
  let k = key "race"
      left = admit one k (yes slot)
      otherSlot = EffectId otherId A.decisionSlot
      rightSide = admit two k (yes otherSlot)
  responses <- race (concat (replicate 16 [left,rightSide]))
  check "two runs both bound the same message"
    (length [() | Fresh _ <- responses] == 1 &&
     length [() | PendingAt _ <- responses] == 15 &&
     length (filter (==KeyConflict) responses) == 16)

-- Quiescence after the final failure and real, joined worker threads.
-- Do not assert which worker won. Every lookup must converge on one result.
recoveryRace :: IO ()
recoveryRace = do
  (_,store,slot) <- D.review
  let k = key "unknown"
      trigger = Message k
      receipt = Receipt 4 Continuing Nothing
  answers <- race (replicate 32 (admit store k (yes slot)))
  check "concurrent duplicate created two positions"
    (length (filter (==Fresh (Position 0 2)) answers) == 1 &&
     length (filter (==PendingAt (Position 0 2)) answers) == 31)
  Just (_,old) <- readView store >>= right . nextTurn
  Nothing <- lookupReceipt store trigger
  results <- race (replicate 32 (driveUntil store 20 trigger))
  check "recovery did not converge" (all (==Reached (Right receipt)) results)
  Reload <- commit old
  -- The original and the retry have identical clocks and workflow inputs.
  -- Even two plans actually racing through commit must install one turn.
  v <- readView store
  [(tool,_)] <- pure (ready (inspect v))
  Saved (Receipt 5 Continuing (Just attempt)) <- D.control store (Claim tool)
  Just (Right saved) <- lookupReceipt store trigger
  final <- readView store
  check "late retry duplicated or changed intent"
    (saved == receipt && revision (inspect final) == 5 && outbox final == [(attempt,Pending)])
  (_,other,slot2) <- D.review
  Fresh _ <- admit other k (yes slot2)
  Just (_,a) <- readView other >>= right . nextTurn
  Just (_,b) <- readView other >>= right . nextTurn
  commits <- race [commit a,commit b]
  check "blind replay committed twice" (Saved receipt `elem` commits && Reload `elem` commits)

rejections :: IO ()
rejections = do
  (_,store,slot) <- D.review
  let bad = SignalTo slot (A.Approved A.Guest A.example)
  before <- readView store
  Fresh _ <- admit store (key "bad") bad
  Fresh _ <- admit store (key "good") (yes slot)
  Just (_,candidate) <- readView store >>= right . nextTurn
  Skipped (Rejected A.Unauthorised) <- commit candidate
  -- Neither the workflow revision nor the admission counter moved.
  Reload <- commit candidate
  after <- readView store
  check "rejected input partly installed" (journal before == journal after && outbox before == outbox after)
  Processed _ (Left (Rejected A.Unauthorised)) <- admit store (key "bad") bad
  Reached (Left (Rejected A.Unauthorised)) <- driveUntil store 20 (Message (key "bad"))
  Right [(_,Right (Receipt 4 Continuing Nothing))] <- D.drainFixture store
  Right [] <- D.drainFixture store
  KeyConflict <- admit store (key "bad") (yes slot)
  pure ()

-- A timer proposal sees an empty inbox. Admission leaves workflow revision
-- and observed time unchanged. The mailbox change alone forces a reread.
timerRace :: IO ()
timerRace = do
  (_,store,slot) <- D.review
  True <- tick store 5
  v <- readView store
  Just (trigger@(Due timer),plan) <- right (nextTurn v)
  Left RequiresInbox <- pure (propose v (Fire timer))
  Left RequiresInbox <- pure (propose v (Signal slot (A.Approved A.Owner A.example)))
  Left RequiresInbox <- pure (propose v (Reply slot A.fakeModel))
  Fresh (Position 5 2) <- admit store (key "tie") (yes slot)
  Saved original <- commit plan
  Fired sameTimer <- readTimer store timer
  check "same-time append displaced timer" (original == sameTimer)
  Reached (Right receipt) <- driveUntil store 0 trigger
  check "timer receipt lost" (receipt == Receipt 4 (Completed A.ExpiredApproval) Nothing)
  Right [(Message _,Left Closed)] <- D.drainFixture store
  Just (Right same) <- lookupReceipt store trigger
  check "late input overwrote timer receipt" (same == receipt)
  Right [] <- D.drainFixture store
  pure ()

-- Two distinct authenticated decisions in the same tick, both orders.
decisionOrder :: Bool -> IO ()
decisionOrder affirmative = do
  (_,store,slot) <- D.review
  True <- tick store 4
  let (first,second) = if affirmative then (yes slot,no slot) else (no slot,yes slot)
  Fresh (Position 4 2) <- admit store (key "z") first
  Fresh (Position 4 3) <- admit store (key "a") second
  True <- tick store 6
  Right [(Message a,Right receipt),(Message b,Left Conflict)] <- D.drainFixture store
  check "worker sorted by message ID or preferred approval"
    (a == key "z" && b == key "a" && committedOutcome receipt ==
       (if affirmative then Continuing else Completed A.Declined))
  Processed (Position 4 3) (Left Conflict) <- admit store (key "a") second
  pure ()

dispatchBarrier :: IO ()
dispatchBarrier = do
  (_,store,slot) <- D.review
  [(notice,_)] <- ready . inspect <$> readView store
  before <- readView store
  old <- right (propose before (Claim notice))
  Fresh _ <- admit store (key "invalid") (SignalTo slot A.fakeModel)
  Reload <- commit old
  Right [(_,Left (Rejected A.Unexpected))] <- D.drainFixture store
  Saved (Receipt _ _ (Just x)) <- D.control store (Claim notice)
  lease <- acquire store (Worker "notice") x 10 >>= right
  Fresh _ <- admit store (key "stop") (no slot)
  Left TurnPending <- propose <$> readView store <*> pure (Cancel notice)
  Left WorkPending <- acquire store (Worker "other") x 10
  NotStarted <- dispatch lease (const (fail "notification overtook denial"))
  Right [(_,Right (Receipt _ (Completed A.Declined) Nothing))] <- D.drainFixture store
  check "notification survived decision" . null . outbox =<< readView store

-- A past alarm can install another timer. Re-select after every turn,
-- including when the new alarm and a queued signal have the same timestamp.
cascade :: IO ()
cascade = do
  let slot = Label "gate"
      first = Label "first"
      second = Label "second"
      rid = RunId 77
      wf :: Workflow () () Bool () String Bool
      wf = Workflow (Definition "cascade" 1)
        (\_ _ -> Right (Await () [After first 2, Listen slot]))
        (\_ _ cause -> case cause of
          Alarm l | l == first -> Right (Await () [After second 3])
          Alarm l | l == second -> Right (Complete False)
          Signalled _ value -> Right (Complete value)
          _ -> Left "unexpected")
        noSettlement (const (Policy MayDetach NoRepeat))
  forM_ [4,5,6] $ \at -> do
    store <- openIsolated wf rid 0 () >>= right
    True <- tick store at
    Fresh _ <- admit store (key "gate") (SignalTo (EffectId rid slot) True)
    True <- tick store 10
    resolutions <- D.drainFixture store >>= right
    v <- readView store
    let History _ _ _ _ _ turns = journal v
        times = [t | Turn _ (At t _) _ _ <- turns]
    check "timer/message merge changed logical origin"
      (times == [2,min 5 at] && status (inspect v) == Finished (at < 5) &&
       length resolutions == (if at < 5 then 2 else 3) && observedAt v == 10)
    forM_ resolutions $ \(trigger,saved) -> do
      Just found <- lookupReceipt store trigger
      check "missing timer or closed-slot receipt" (found == saved)

-- A committed definition fault differs from input rejection. The receipt,
-- triggering input and disposition survive, with no partial decision.
faultReceipt :: IO ()
faultReceipt = do
  let rid = RunId 17
      slot = Label "review"
      wf :: Workflow () () Bool () String ()
      wf = Workflow (Definition "fault" 1)
        (\_ _ -> Right (Await () [Listen slot]))
        (\_ _ _ -> Right (Await () [After (Label "partial") 1,Listen slot]))
        noSettlement (const (Policy MayDetach NoRepeat))
      msg = SignalTo (EffectId rid slot) True
      receipt = Receipt 1 (DefinitionFault (InvalidDecision (Reused slot))) Nothing
  store <- openIsolated wf rid 0 () >>= right
  Fresh pos <- admit store (key "fault") msg
  Reached (Right saved) <- driveUntil store 20 (Message (key "fault"))
  Processed same (Right again) <- admit store (key "fault") msg
  v <- readView store
  restored <- right (restore wf (journal v))
  check "inconsistent definition fault or partial turn"
    (saved == receipt && again == receipt && same == pos &&
     lifecycle (inspect v) == [(EffectId rid slot,Answered True)] &&
     snapshot restored == inspect v && null (outbox v))

tests :: IO ()
tests = do
  identity
  cascade
  faultReceipt
  replicateM_ 8 competingRuns
  replicateM_ 8 recoveryRace
  rejections
  timerRace
  mapM_ decisionOrder [False,True]
  dispatchBarrier
  forM_ [(4,6,(4,A.Done,1)),(5,5,(5,A.ExpiredApproval,0)),(5,6,(5,A.ExpiredApproval,0)),
         (6,6,(6,A.ExpiredApproval,0)),(4,9,(4,A.AuthorizationExpired,0))] $ \(arrival,wake,expected) ->
    D.ai arrival wake >>= check "deadline or grant expiry" . (==expected)
  forM_ [minBound..maxBound] $ \loss ->
    D.fx loss >>= check (show loss) . (==(6,9,S.Purchased,1,110300))
  putStrLn "Inbox passed: identity, immutable positions, rejection, timers, dispatch, concurrent recovery, AI and FX."
