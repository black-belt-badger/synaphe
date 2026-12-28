-- | Pure, single-writer semantics. A claim only queues an attempt.
-- Reconstructing a history never returns a delivery to the caller.
module Synaphe.Deterministic
  ( RunId(..), EffectId(..), label, Attempt, effectId, attemptNumber, TimerId, TimerKind(..), timerKind, armedAt, requestSpec
  , Session, Run, Status(..), Disposition(..), Phase(..), Error(..), Violation(..), Fault(..)
  , Input(..), Command(..), History(..), Turn(..)
  , start, advance, restore, resume, snapshot, history, latestTurn
  , pendingDispatch, requestContract, status, dispositionOf, now, revision, ready, inFlight, listeners, timers, lifecycle
  ) where

import Synaphe.Deterministic.Internal
