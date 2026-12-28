{-# LANGUAGE GADTs, RankNTypes, DeriveGeneric, DeriveAnyClass #-}
-- Trusted host operations. Opaque business data is tagged and versioned.
module Synaphe.Storage.Types where
import Data.Binary (Binary)
import GHC.Generics (Generic)
import Synaphe.Storage.Wire ()

import Synaphe.Storage.Frame
import Numeric.Natural (Natural)
import Synaphe (Definition, Label, Policy, SendBy, ReplyTimeout, Time)

-- A handle is bound to one authority, including its identity domain.
-- A restore that could have lost accepted writes must fence the old epoch.
newtype Authority = Authority String deriving (Eq,Show,Generic,Binary)
newtype Epoch = Epoch Natural deriving (Eq,Ord,Show,Generic,Binary)
newtype Run = Run Natural deriving (Eq,Ord,Show,Generic,Binary)
newtype Rev = Rev Natural deriving (Eq,Ord,Show,Generic,Binary)
newtype OpId = OpId String deriving (Eq,Show,Generic,Binary)
newtype SeqNo = SeqNo Natural deriving (Eq,Ord,Show,Generic,Binary)
newtype Fence = Fence Natural deriving (Eq,Ord,Show,Generic,Binary)
newtype Worker = Worker String deriving (Eq,Show,Generic,Binary)
newtype Duration = Duration Natural deriving (Eq,Show,Generic,Binary)
-- Codec name, schema version, canonical bytes. Force and validate before commit.
data Format = Format Definition Natural Natural deriving (Eq,Show,Generic,Binary) -- engine, ordering versions
data StartKey = StartKey String String Frame deriving (Eq,Show,Generic,Binary) -- tenant, family, business key
data Resource = Resource String String Frame deriving (Eq,Show,Generic,Binary)
data Start = Start StartKey Format Frame [Resource] deriving (Eq,Show,Generic,Binary)
data Message = Message String String String deriving (Eq,Ord,Show,Generic,Binary) -- tenant, source, caller key
data Target = Reply Label | LiveSignal Label | BufferedSignal Label | Cancel Label
  deriving (Eq,Show,Generic,Binary)
data Envelope = Envelope Run Message Target Frame deriving (Eq,Show,Generic,Binary)
data Position = Position Time SeqNo deriving (Eq,Show,Generic,Binary)
-- Local identifiers below are interpreted inside the enclosing run.
data Attempt = Attempt Label Natural deriving (Eq,Show,Generic,Binary)
data TimerKind = Limit Label | Response Attempt | Alarm Label deriving (Eq,Show,Generic,Binary)
-- Revision at which this continuous activation began, including revision 0.
data TimerRef = TimerRef TimerKind Rev deriving (Eq,Show,Generic,Binary)
data Trigger = Mail Message Position | Due TimerRef Time deriving (Eq,Show,Generic,Binary)
data Control = Claim Label | Retry Attempt deriving (Eq,Show,Generic,Binary)
data Turn = Turn Rev Time Frame (Maybe Attempt) deriving (Eq,Show,Generic,Binary)
data Resolution = Rejected Frame | Accepted Turn deriving (Eq,Show,Generic,Binary)
data MailState = Pending Position | Resolved Position Resolution deriving (Eq,Show,Generic,Binary)
data TimerState = Scheduled Time | Superseded Rev | Fired Turn deriving (Eq,Show,Generic,Binary)

data Intake = KeepOpen | PauseFresh deriving (Eq,Show,Generic,Binary)
data Slot = Slot OpId Label SeqNo Time Intake deriving (Eq,Show,Generic,Binary)
data Grant = Grant Authority Run Attempt Worker Epoch Fence Time deriving (Eq,Show,Generic,Binary)
data Transport = Delivered | Refused | Unknown deriving (Eq,Show,Generic,Binary)
data Relay = ReadyToLease | Leased Grant | Sending Grant | Recorded Grant
  deriving (Eq,Show,Generic,Binary)
data Job = Job Attempt Frame Policy SendBy ReplyTimeout Relay deriving (Eq,Show,Generic,Binary)
data Obligation = Obligation Attempt Policy deriving (Eq,Show,Generic,Binary)
-- A consistent restored image. Derived fields need not be physically stored.
data Status = Waiting | Completed Frame | Faulted Frame deriving (Eq,Show,Generic,Binary)
data Image = Image
  { runId :: Run, binding :: Start, initial :: Frame, turns :: [Turn]
  , workflowRev :: Rev, clockFloor :: Time, lastPosition :: SeqNo, lastFence :: Fence
  , mailbox :: [(Envelope,MailState)], timers :: [(TimerRef,TimerState)]
  , slot :: Maybe Slot, relay :: [Job], obligations :: [Obligation]
  , ready :: [(Label, Frame)], status :: Status
  } deriving (Eq,Show,Generic,Binary)

-- No code pointers, driver handles, cached Sessions or executable leases.
-- A transition candidate is computed in the trusted runtime. The live winner
-- and all dependencies are rechecked before accepting the prepared bytes.
data Plan = Plan Run Format Rev Trigger Decision deriving (Eq,Show,Generic,Binary)
data Decision = RejectInput Frame | Install Frame deriving (Eq,Show,Generic,Binary)
data StartResult = Created Run | Loaded Run | StartConflict | Owned | InvalidStart Frame
  deriving (Eq,Show,Generic,Binary)
data Admission = Inserted Position | Existing MailState | KeyConflict | Deferred | ListenerClosed
  deriving (Eq,Show,Generic,Binary)
data Publication = Saved Resolution | Stale deriving (Eq,Show,Generic,Binary)
data Denial = NoSuchWork | Ineligible | Busy | WrongEpoch | InvalidDuration | NeedsReview
  deriving (Eq,Show,Generic,Binary)
data Exposure = Exposure Grant Rev Frame SendBy deriving (Eq,Show,Generic,Binary)
data Finish = RecordedOutcome | LostAuthority | Unconfirmed deriving (Eq,Show,Generic,Binary)

data Command a where
  StartOrLoad :: Start -> Command StartResult
  Admit       :: Envelope -> Command Admission
  Publish     :: Plan -> Command Publication
  Local       :: Run -> Rev -> Control -> Command Publication
  Reserve     :: Run -> Label -> Intake -> Duration -> Command (Either Denial Slot)
  ReserveDispatch :: Run -> Label -> Intake -> Duration -> Command (Either Denial Slot)
  Acquire     :: Run -> Attempt -> Worker -> Duration -> Command (Either Denial Grant)
  Begin       :: Grant -> Command (Either Denial Exposure)
  Finish      :: Grant -> Transport -> Command Finish

-- OpId identifies a single request, not the message, run or external operation.
-- Keep it and the exact command binding before submitting. The handle checks
-- the authority, epoch, command tag and canonical bytes on every request.
data Request a = Request Authority Epoch OpId (Command a)
data Failure = Unavailable | Incompatible | Corrupt | Fenced | Exhausted | Unauthorized | MissingRun | ClockRegression | InvalidPage
             | Incomplete | Contended | ConstraintViolation | SchemaMismatch | StorageFull | StorageIO | Locked
  deriving (Eq,Show,Generic,Binary)
data Write a = Applied a | Replayed a | BindingConflict | Aborted Failure
             | InDoubt (Request a)
data Evidence a = NotObserved | Found a | DifferentBinding | Retired deriving (Eq,Show,Generic,Binary)
type Observation a = Either Failure (Evidence a)
-- A bounded recommendation, never authority to perform an external action.
data Work = Process Trigger | ClaimEffect Rev Label | LeaseAttempt Attempt
          | WaitUntil Time | CheckReceiver Attempt | NoWork | RunComplete | InspectFault
  deriving (Eq,Show)

-- Stable across grants, attempts and epochs. Receiver adapters may translate
-- this to the business key embedded in the immutable action.
data OperationKey = OperationKey Authority Run Label deriving (Eq,Show,Generic,Binary)

data Query a where
  Locate   :: StartKey -> Query (Run,Format)
  -- The next reservable label, wrapping after the given label. A live slot
  -- suppresses new recommendations. This advisory read never changes order.
  Reservable :: Run -> Maybe Label -> Query (Maybe Label)
  NextCheck :: Run -> Maybe Label -> Query (Maybe Attempt)
  NextWork :: Run -> Query Work
  ReadTurns :: Run -> Rev -> Natural -> Query [Turn] -- strictly after Rev
  Business :: Start -> Query Run
  ReadObligations :: Run -> Maybe Label -> Natural -> Query [Obligation]
  ByRun    :: Run -> Query Image
  NextPlan :: Run -> Query (Maybe Plan)
  MessageStatus :: Envelope -> Query MailState
  TimerStatus :: Run -> TimerRef -> Query TimerState
  Outcome :: Request a -> Query a

-- Opaque pagination over candidate runs. A complete sweep wraps to the start.
newtype Cursor = Cursor Frame deriving (Eq,Show,Generic,Binary)
data Reason = Inbox | Timer | Unclaimed | SlotDue | RelayDue | Reconcile | Fault
  deriving (Eq,Show,Generic,Binary)
data Hint = Hint Run [Reason] deriving (Eq,Show,Generic,Binary)
data Page = Page [Hint] (Maybe Cursor) (Maybe Time) deriving (Eq,Show,Generic,Binary)
data Storage m = Storage
  { submit :: forall a. Request a -> m (Write a)
  , observe :: forall a. Query a -> m (Observation a)
  , discover :: Maybe Cursor -> Natural -> m (Either Failure Page)
  }
