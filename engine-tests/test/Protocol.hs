module Protocol (tests) where

import Control.Monad (forM_)
import Harness
import Synaphe
import Synaphe.Deterministic

type Fixture = Workflow () () Bool () String Label

fixture :: [Effect () Bool] -> Fixture
fixture effects = Workflow (Definition "fixture" 1) (\_ () -> Right (Await () effects)) step noSettlement (const (Policy MayDetach SameOperationKey))
  where
    step _ _ cause = case cause of
      Answer k _ _ -> Right (Complete k)
      Signalled k _ -> Right (Complete k)
      Alarm _ -> Left "impossible alarm"
      TimedOut _ _ -> Right (Await () [])
      Cancelled k _ -> Right (Complete k)
      RetryExpired _ _ -> Right (Await () [])
      Expired k _ -> Right (Complete k)

tests :: Either String Int
tests = do
  let l = Label "left"
      r = Label "right"
      first = send l (Policy MayDetach NoRepeat) ()
      second = send r (Policy MayDetach NoRepeat) ()
      run wf = start wf (RunId 100) 0 ()
      invalid reason effects = rejected (InvalidStart reason) (run (fixture effects))
  require "Empty or invalid wait" (invalid EmptyWait [] && invalid (Reused l) [first,first] &&
    invalid EmptyWait [first,Clean (Detach l)] && invalid (InvalidDuration l) [After l 0] &&
    invalid InvalidLabel [Listen (Label "")])
  let faulting = fixture [After l 1,second]
  bad <- checked (run faulting)
  fault <- fireNext bad
  require "Poisoned timer" (status (snapshot fault) == Faulted () (InternalRejection "impossible alarm") &&
    null (timers (snapshot fault)) && null (ready (snapshot fault)) && revision (snapshot fault) == 1)
  (queued,_) <- only "preserved work" (ready (snapshot bad))
  require "Fault is terminal" (rejected Closed (advance fault (At 2 (Claim queued))))
  let parallel = fixture [first,second]
  pair <- checked (run parallel)
  let get tag = only "labelled request" [k | (k,_) <- ready (snapshot pair), label k == tag]
  x <- get l
  y <- get r
  (one,maybeX) <- checked (advance pair (At 0 (Claim x)))
  firstX <- maybe (Left "missing x") Right maybeX
  startedX <- beginAttempt 0 firstX one
  (_,_,two) <- dispatch 0 startedX
  left <- accept (At 1 (Reply x True)) two
  right <- accept (At 1 (Reply y True)) two
  require "Identical payloads distinguishable" (status (snapshot left) == Finished l &&
    status (snapshot right) == Finished r && x /= y)
  let unsafe = fixture [send l (Policy MustResolve NoRepeat) (),Listen r]
  writes <- checked (run unsafe)
  (active,_,dispatched) <- dispatch 0 writes
  sig <- only "operator channel" (listeners (snapshot dispatched))
  require "Mismatched signal/reply" (rejected NotListening (advance dispatched (At 0 (Signal (effectId active) True)))
    && rejected NotInFlight (advance dispatched (At 0 (Reply sig True))))
  unresolved <- accept (At 1 (Signal sig True)) dispatched
  require "Completion hid an unresolved write" (status (snapshot unresolved) ==
    Faulted () (InvalidDecision (Unresolved l)))
  let illegal = unsafe { react = \_ _ _ -> Right (Await () [Clean (WithdrawUnstarted l)]) }
  cancelling <- checked (run illegal)
  (_,_,started) <- dispatch 0 cancelling
  failed <- accept (At 1 (Signal sig True)) started
  require "Cancellation erased a write" (status (snapshot failed) ==
    Faulted () (InvalidDecision (CannotWithdraw l)) && length (inFlight (snapshot failed)) == 1)
  let retrying = fixture [Request l (Policy MustResolve SameOperationKey) () NoLimit (Within 2)]
  pending <- checked (run retrying)
  (old,_,before) <- dispatch 0 pending
  (_,timer) <- only "response timer" (timers (snapshot before))
  (again,_,after) <- retry 1 old before
  require "Attempt timer leaked across retry" (rejected UnknownTimer (advance after (At 2 (Fire timer))) &&
    rejected StaleAttempt (advance after (At 1 (Retry old))) && effectId old == effectId again &&
    attemptNumber again == 2 && map fst (timers (snapshot after)) == [3])
  done <- respond 2 old True after
  require "Original attempt can still reply" (status (snapshot done) == Finished l)
  -- A small independent oracle checks all queue delays, deadlines and reply
  -- delays in a bounded grid. The expected clock does not use the interpreter.
  let grid = [(limit,claim,delay) | limit <- [1..5], claim <- [0..6], delay <- [1..4]]
  forM_ grid $ \(limit,claim,delay) -> do
    let wf = fixture [Request l (Policy MustResolve NoRepeat) () (Before limit) (Within delay)]
    q <- checked (run wf)
    (key,_) <- only "one request" (ready (snapshot q))
    let labelCase = show (limit,claim,delay)
    case compare claim limit of
      LT -> do
        (attempt,_,sent) <- dispatch claim q
        require labelCase (map fst (timers (snapshot sent)) == [claim+delay])
        timed <- fireNext sent
        require labelCase (lookup key (lifecycle (snapshot timed)) == Just (Uncertain attempt))
        answered <- respond (claim+delay) attempt True timed
        immediate <- respond (claim+delay) attempt True sent
        require labelCase (all ((== Finished l) . status . snapshot) [answered,immediate])
      _ -> do
        (due,alarm) <- only "one limit" (timers (snapshot q))
        let reason = if claim == limit then PastLimit else TimerOverdue alarm
        require labelCase (due == limit && rejected reason (advance q (At claim (Claim key))))
        expired <- fireNext q
        require labelCase (status (snapshot expired) == Finished l && null (inFlight (snapshot expired)))
  sum <$> sequence [checkReplay faulting fault, checkReplay parallel left,checkReplay parallel right,
                    checkReplay unsafe unresolved,checkReplay illegal failed,checkReplay retrying done]
