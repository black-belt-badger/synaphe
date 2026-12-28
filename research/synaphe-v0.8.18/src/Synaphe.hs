-- | A definition is code. Its initial input, decisions and observations are data.
module Synaphe
  ( Time, Label(..), Definition(..), Workflow(..), Transition, noSettlement
  , Decision(..), Effect(..), Cleanup(..), Policy(..), EndRule(..), Repeat(..), supports
  , SendBy(..), ReplyTimeout(..), Cause(..), send
  ) where

import Numeric.Natural (Natural)

type Time = Natural
newtype Label = Label String deriving (Eq, Ord, Show)
data Definition = Definition String Natural deriving (Eq, Show)

data Workflow i s e a err r = Workflow
  { definition :: Definition
  , initialise :: Time -> i -> Either err (Decision s e a r)
  , react :: Transition s e a err r
  -- | Validate alternate evidence against the original immutable request.
  , settles :: a -> e -> Bool
  -- | Trusted, pure adapter contract for this definition version.
  , capabilities :: a -> Policy
  }

-- | Workflows that accept only direct replies need no alternate evidence.
noSettlement :: a -> e -> Bool
noSettlement _ _ = False

type Transition s e a err r =
  Time -> s -> Cause a e -> Either err (Decision s e a r)

-- | Await adds work. Complete refuses to abandon MustResolve requests.
data Decision s e a r = Await s [Effect a e] | Complete r | Finish r [Cleanup e]
  deriving (Eq, Show)

-- | Finish cannot enqueue new work. The same operations are available
-- during Await via Clean. Withdrawal and settlement are strict assertions.
data Cleanup e
  = Disarm Label
  | StopListening Label
  | Detach Label
  | WithdrawUnstarted Label
  | Settle Label e
  deriving (Eq, Show)

-- | Closing an obligation and repeating delivery are independent.
data EndRule = MustResolve | MayDetach deriving (Eq, Show)
data Repeat = NoRepeat | SameOperationKey deriving (Eq, Show)
data Policy = Policy { endRule :: EndRule, repeatRule :: Repeat }
  deriving (Eq, Show)

-- | An author may restrict either adapter permission, never expand it.
supports :: Policy -> Policy -> Bool
supports available requested =
  (endRule requested == MustResolve || endRule available == MayDetach) &&
  (repeatRule requested == NoRepeat || repeatRule available == SameOperationKey)

data SendBy = NoLimit | Before Time deriving (Eq, Show)
data ReplyTimeout = NoTimeout | Within Natural deriving (Eq, Show)

-- | Request takes an exclusive absolute send-by limit and a relative response
-- timeout. Labels are single-use within one run. Listen accepts one signal.
data Effect a e
  = Request Label Policy a SendBy ReplyTimeout
  | After Label Natural
  | Listen Label
  | Clean (Cleanup e)
  deriving (Eq, Show)

send :: Label -> Policy -> a -> Effect a e
send k p a = Request k p a NoLimit NoTimeout

-- | Cancelled and Expired certify that no dispatch began. RetryExpired
-- closes only the new attempt's window. An earlier start may still complete.
data Cause a e
  = Answer Label a e
  | Cancelled Label a
  | Expired Label a
  | RetryExpired Label a
  | TimedOut Label a
  | Alarm Label
  | Signalled Label e
  deriving (Eq, Show)
