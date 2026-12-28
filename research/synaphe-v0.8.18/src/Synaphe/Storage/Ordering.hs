-- Executable rules shared by adapters. Inputs are validated, consistent
-- projections. The storage transaction still has to protect these reads.
module Synaphe.Storage.Ordering where

import Data.List (minimumBy)
import Data.Ord (comparing)
import Numeric.Natural (Natural)
import Synaphe.Storage
import Synaphe (Label, Time)

data Next = Idle | Handle Trigger | Dispatch Label deriving (Eq,Show)

-- Freeze the v0.5.1 tie order independently of Haskell declaration order.
tie :: TimerRef -> (Int, Label, Natural, Rev)
tie (TimerRef kind born) = case kind of
  Limit k -> (0,k,0,born)
  Response (Attempt k n) -> (1,k,n,born)
  Alarm k -> (2,k,0,born)

least :: Ord b => (a -> b) -> [a] -> Maybe a
least _ [] = Nothing
least f xs = Just (minimumBy (comparing f) xs)

earliest :: [(TimerRef,Time)] -> Maybe (TimerRef,Time)
earliest = least (\(ref,due) -> (due,tie ref))

-- The slot has already been retired if its effect was withdrawn or started.
choose :: Time -> [(Message,Position)] -> [(TimerRef,TimerState)] -> Maybe Slot -> Next
choose t pending calendar reserved = case nextDue of
  Just (ref,due) | maybe True (\(_,Position at _) -> due <= at) headMail ->
    Handle (Due ref due)
  _ | Just (Slot _ k through end _) <- reserved, t < end, nextDue == Nothing
    , maybe True (\(_,Position _ n) -> n > through) headMail -> Dispatch k
    | Just (k,p) <- headMail -> Handle (Mail k p)
    | otherwise -> Idle
  where
    headMail = least (\(_,Position _ n) -> n) pending
    nextDue = earliest
      [(ref,due) | (ref,Scheduled due) <- calendar, due <= t]

stillWins :: Time -> Image -> Plan -> Bool
stillWins sample image (Plan rid fmt rev trigger decision) =
  rid == runId image && fmt == installed && rev == workflowRev image &&
  choose (max sample (clockFloor image)) pending (timers image) (slot image) == Handle trigger &&
  case (trigger,decision) of (Due {}, RejectInput _) -> False; _ -> True
  where
    Start _ installed _ _ = binding image
    pending = [(key,p) | (Envelope _ key _ _,Pending p) <- mailbox image]
