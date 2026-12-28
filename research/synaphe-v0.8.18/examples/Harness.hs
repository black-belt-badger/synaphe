module Harness
  ( beginAttempt, checked, only, require, accept, dispatch, retry, respond, fireNext, checkReplay
  , rejected
  ) where

import Control.Monad (unless)
import Synaphe
import Synaphe.Deterministic

require :: String -> Bool -> Either String ()
require message ok = unless ok (Left message)

checked :: Show err => Either err x -> Either String x
checked = either (Left . show) Right

only :: String -> [x] -> Either String x
only _ [x] = Right x
only name _ = Left ("Expected one " ++ name)

rejected :: Eq err => err -> Either err x -> Bool
rejected expected = either (== expected) (const False)

accept :: (Show err,Eq e) => Input e -> Session i s e a err r -> Either String (Session i s e a err r)
accept input session = do
  (next,delivery) <- checked (advance session input)
  case delivery of
    Nothing -> Right next
    Just _ -> Left "Unexpected handoff"

beginAttempt :: (Show err,Eq e) => Time -> Attempt -> Session i s e a err r
             -> Either String (Session i s e a err r)
beginAttempt t x = accept (At t (BeginDispatch (effectId x) (attemptNumber x)))

handoff :: (Show err,Eq e) => Input e -> Session i s e a err r
        -> Either String (Attempt,a,Session i s e a err r)
handoff input@(At t _) session = do
  (next,delivery) <- checked (advance session input)
  case delivery of
    Just x -> do
      sent <- beginAttempt t x next
      a <- maybe (Left "Missing started payload") Right (lookup x (inFlight (snapshot sent)))
      Right (x,a,sent)
    Nothing -> Left "No handoff"

dispatch :: (Show err,Eq e) => Time -> Session i s e a err r
         -> Either String (Attempt,a,Session i s e a err r)
dispatch t session = do
  (k,_) <- only "ready effect" (ready (snapshot session))
  handoff (At t (Claim k)) session

retry :: (Show err,Eq e) => Time -> Attempt -> Session i s e a err r
      -> Either String (Attempt,a,Session i s e a err r)
retry t old = handoff (At t (Retry old))

respond :: (Show err,Eq e) => Time -> Attempt -> e -> Session i s e a err r
        -> Either String (Session i s e a err r)
respond t attempt e = accept (At t (Reply (effectId attempt) e))

fireNext :: (Show err,Eq e) => Session i s e a err r -> Either String (Session i s e a err r)
fireNext session = case timers (snapshot session) of
  [] -> Left "Expected a timer"
  (due,k):_ -> accept (At due (Fire k)) session

checkReplay :: (Eq i,Eq s,Eq a,Eq e,Eq r,Eq err,Show err)
            => Workflow i s e a err r -> Session i s e a err r -> Either String Int
checkReplay wf session = do
  let h@(History def rid t i first turns) = history session
      check n = do
        saved <- checked (restore wf (History def rid t i first (take n turns)))
        final <- checked (resume saved h)
        require ("Replay differs at split " ++ show n)
          (snapshot final == snapshot session && history final == h)
  mapM_ check [0..length turns]
  pure (length turns + 1)
