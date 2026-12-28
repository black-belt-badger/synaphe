{-# LANGUAGE TypeFamilies #-}
-- One registry owns a single atomic state for all its runs. Business keys
-- are installed once under the start lock. Stores never leave the registry.
module Synaphe.Runtime.Internal where

import Control.Concurrent.MVar (MVar, modifyMVar, modifyMVarMasked, newMVar, readMVar)
import Control.Exception (evaluate)
import Data.List (find)
import Data.Maybe (isNothing)
import Numeric.Natural (Natural)
import Synaphe
import Synaphe.Deterministic

newtype Worker = Worker String deriving (Eq, Show)
newtype Fence = Fence Natural deriving (Eq, Ord, Show)
fenceNumber :: Fence -> Natural
fenceNumber (Fence n) = n

data Grant = Grant Worker Fence Time deriving (Eq, Show)
data RowState = Pending | Leased Worker Fence Time | Sending Worker Fence Time
              | Delivered deriving (Eq, Show)
data Job a = Job Attempt a Policy SendBy RowState

-- The host authenticates the tenant and source. Run and target are part
-- of the immutable binding, deliberately absent from the lookup key.
data MessageKey = MessageKey String String String deriving (Eq, Show)
data Incoming e = ReplyTo EffectId e | SignalTo EffectId e | CancelRequest EffectId deriving (Eq, Show)
data Position = Position { admittedAt :: Time, sequenceNo :: Natural } deriving (Eq, Show)
data Trigger = Message MessageKey | Due TimerId deriving (Eq, Show)
type Resolution err r = Either (Error err) (Receipt err r)
data Admission err r
  = Fresh Position | PendingAt Position | Processed Position (Resolution err r)
  | KeyConflict | WrongRun | TryLater | ListenerClosed
  deriving (Eq, Show)

data Entry e err r = Entry MessageKey (Incoming e) Position (Maybe (Resolution err r))
data Inbox e err r = Inbox
  { lastSequence :: Natural
  , -- Oldest first. Keep processed bindings and negative results.
    entries :: [Entry e err r]
  , fired :: [(TimerId, Receipt err r)], retired :: [TimerId]
  }

-- Preserve the existing Store (Session ...) action type. No type erasure
-- or dynamic casts when a caller retrieves an old domain-specific receipt.
type family Mail session where
  Mail (Session i s e a err r) = Inbox e err r

data DB session a = DB
  { wall :: Time, fence :: Natural, current :: session, jobs :: [Job a]
  , mailbox :: Mail session, mailVersion :: Natural, reserved :: Maybe Opportunity
  }
type Runs session a = [(RunId, DB session a)]
data Store session a = Store RunId (MVar (Runs session a))

-- Only start can create a store handle. A handle always focuses an existing
-- entry. The effectful part of a write is just one atomic replacement.
focus :: RunId -> Runs session a -> DB session a
focus rid runs = case lookup rid runs of
  Just db -> db
  Nothing -> error "Synaphe: missing registered store"

-- Replace in place. In particular, repeated writes to one run should not
-- build a chain of deferred filters over the rest of the registry.
replaceRun :: RunId -> DB session a -> Runs session a -> Runs session a
replaceRun rid db runs = case break ((==rid) . fst) runs of
  (prefix,_:rest) -> prefix ++ (rid,db) : rest
  _ -> error "Synaphe: missing registered store"

-- Force the decision to replace the root while modifyMVar can still
-- restore it. A failing equality test must not poison unrelated runs.
transaction :: MVar a -> (a -> (a,b)) -> IO b
transaction ref f = modifyMVar ref $ \old -> do
  (next,result) <- evaluate (f old)
  next' <- evaluate next
  result' <- evaluate result
  pure (next',result')

modifyStore :: Store session a -> (DB session a -> (DB session a,b)) -> IO b
modifyStore (Store rid ref) update = transaction ref $ \runs ->
  case update (focus rid runs) of
    (db,result) -> db `seq` (replaceRun rid db runs, result)

data View session a = View (Store session a) (DB session a)
-- | A snapshot of the accepted turn, independent of subsequent reads.
data Receipt err r = Receipt
  { committedRevision :: Natural
  , committedOutcome :: Disposition err r
  , queuedAttempt :: Maybe Attempt
  } deriving (Eq, Show)
data Commit err r = Saved (Receipt err r) | Skipped (Error err) | Reload deriving (Eq, Show)
newtype Proposal err r = Proposal (IO (Commit err r))
data AcquireError = WorkPending | Busy | Missing | BadDuration | NeedsReview | WindowClosed
  deriving (Eq, Show)
data Ack = Accepted | Unknown | ReceiverRefused deriving (Eq, Show)
data Outcome = NotStarted | Recorded | LostAuthority Ack | Unconfirmed Ack
  deriving (Eq, Show)
data Delivery a = Delivery Attempt Fence a
newtype Lease a = Lease ((Delivery a -> IO Ack) -> IO Outcome)

deliveryAttempt :: Delivery a -> Attempt
deliveryAttempt (Delivery x _ _) = x
deliveryKey :: Delivery a -> EffectId
deliveryKey = effectId . deliveryAttempt
deliveryFence :: Delivery a -> Fence
deliveryFence (Delivery _ f _) = f
payload :: Delivery a -> a
payload (Delivery _ _ a) = a

-- | A registry binds one definition and one business-key projection at
-- installation. Callers supply only the canonical input and creation time.
newtype Registry i err store = Registry
  (Time -> i -> IO (Either (StartError err) (Start store)))

data Start store = Created RunId store | Loaded RunId store
data StartError err = StartConflict RunId | OwnershipConflict RunId | StartRejected (Error err)
  deriving (Eq, Show)

-- | Allocate once per authoritative namespace and share across all callers.
-- Both key equality and input equality must remain stable. The index is
-- intentionally linear for this in-memory reference implementation.
newRegistry :: (Eq key, Eq i)
            => String -> (i -> key) -> Workflow i s e a err r
            -> IO (Registry i err (Store (Session i s e a err r) a))
newRegistry namespace keyOf =
  newRegistryWithOwnership namespace keyOf (const ([] :: [()]))

-- | The application projects independent exclusive resources. Check and
-- install the entire binding in the same critical section as first start.
-- Resources remain bound even after completion or a definition fault.
newRegistryWithOwnership :: (Eq key, Eq resource, Eq i)
                         => String -> (i -> key) -> (i -> [resource])
                         -> Workflow i s e a err r
                         -> IO (Registry i err (Store (Session i s e a err r) a))
newRegistryWithOwnership namespace keyOf resourcesOf wf = do
  directory <- newMVar []
  index <- newMVar (1,[],[])
  pure $ Registry $ \at input -> modifyMVarMasked index $ \saved@(next,bindingsByKey,owners) -> do
    let key = keyOf input
        resources = resourcesOf input
    case lookup key bindingsByKey of
      Just (original,rid,store)
        | original == input -> pure (saved, Right (Loaded rid store))
        | otherwise -> pure (saved, Left (StartConflict rid))
      Nothing -> case [rid | resource <- resources, Just rid <- [lookup resource owners]] of
        ownerId:_ -> pure (saved, Left (OwnershipConflict ownerId))
        [] -> do
          let rid = RegisteredRun namespace next
          case start wf rid at input of
            Left err -> pure (saved, Left (StartRejected err))
            Right session -> do
              store <- install directory rid at session
              let entry = (key,(input,rid,store))
                  bindings = [(resource,rid) | resource <- resources]
              pure ((next+1,entry:bindingsByKey,bindings ++ owners), Right (Created rid store))

-- | Loading returns the original live store, including terminal states.
-- The supplied time affects creation only. A lost response can be retried.
startOrLoad :: Registry i err store -> Time -> i
            -> IO (Either (StartError err) (Start store))
startOrLoad (Registry begin) = begin

-- | Low-level constructor for isolated simulations. Each call creates a
-- separate authority, even when supplied with the same run ID.
openIsolated :: Workflow i s e a err r -> RunId -> Time -> i
     -> IO (Either (Error err) (Store (Session i s e a err r) a))
openIsolated wf rid t input = case start wf rid t input of
  Left err -> pure (Left err)
  Right session -> do
    directory <- newMVar []
    Right <$> install directory rid t session

install :: MVar (Runs (Session i s e a err r) a) -> RunId -> Time
        -> Session i s e a err r -> IO (Store (Session i s e a err r) a)
install directory rid t session = do
  let db = DB t 0 session [] (Inbox 0 [] [] []) 0 Nothing
  modifyMVarMasked directory $ \runs -> pure ((rid,db):runs,())
  pure (Store rid directory)

tick :: Store session a -> Time -> IO Bool
tick store t = modifyStore store $ \db ->
  if t < wall db then (db,False) else (db { wall = t },True)

observedAt :: View session a -> Time
observedAt (View _ db) = wall db

readView :: Store session a -> IO (View session a)
readView store@(Store rid ref) = View store . focus rid <$> readMVar ref

inspect :: View (Session i s e a err r) a -> Run s e a err r
inspect (View _ db) = snapshot (current db)

journal :: View (Session i s e a err r) a -> History i s e a err r
journal (View _ db) = history (current db)

outbox :: View session a -> [(Attempt, RowState)]
outbox (View _ db) = [(x,st) | Job x _ _ _ st <- jobs db]

-- Durable backends must index this set for discovery. A transport ACK
-- alone never discharges one of these business obligations.
unanswered :: View (Session i s e a err r) a -> [(Attempt,Policy)]
unanswered v = [(x,p) | (x,_) <- inFlight run,
                 Just (p@(Policy MustResolve _),_) <- [requestContract (effectId x) run]]
  where run = inspect v

incomingCommand :: Incoming e -> Command e
incomingCommand (CancelRequest k) = Cancel k
incomingCommand (ReplyTo k e) = Reply k e
incomingCommand (SignalTo k e) = Signal k e

destination :: Incoming e -> RunId
destination (CancelRequest (EffectId rid _)) = rid
destination (ReplyTo (EffectId rid _) _) = rid
destination (SignalTo (EffectId rid _) _) = rid

-- A retry cannot re-stamp or re-sequence the original delivery. Check the
-- entire registry, including closed runs, in the same write as insertion.
admit :: Eq e => Store (Session i s e a err r) a -> MessageKey -> Incoming e
      -> IO (Admission err r)
admit = admitWith False

-- Applications requiring a live listener can reject premature commands.
-- Check retries first, even after the corresponding listener was retired.
admitSignal :: Eq e => Store (Session i s e a err r) a -> MessageKey -> EffectId -> e
            -> IO (Admission err r)
admitSignal store key slot event = admitWith True store key (SignalTo slot event)

admitWith :: Eq e => Bool -> Store (Session i s e a err r) a -> MessageKey -> Incoming e
          -> IO (Admission err r)
admitWith requireOpen (Store rid ref) key msg = transaction ref $ \runs ->
  let db = focus rid runs
      box = mailbox db
      known = [(runId,original,pos,result) | (runId,other) <- runs,
                Entry k original pos result <- entries (mailbox other), k == key]
  in if destination msg /= rid then (runs,WrongRun) else case known of
    (ownerId,original,pos,result):_
      | ownerId /= rid || original /= msg -> (runs,KeyConflict)
      | otherwise -> (runs,maybe (PendingAt pos) (Processed pos) result)
    [] | Just slot <- activeSlot db, intake slot == PauseFresh -> (runs,TryLater)
       | requireOpen, SignalTo target _ <- msg,
         target `notElem` listeners (snapshot (current db)) -> (runs,ListenerClosed)
    [] ->
      let n = lastSequence box + 1
          pos = Position (wall db) n
          updated = box { lastSequence = n, entries = entries box ++ [Entry key msg pos Nothing] }
          saved = db { mailbox = updated, mailVersion = mailVersion db + 1 }
      in (replaceRun rid saved runs, Fresh pos)

-- An opportunity orders a start, but is never a grant. Later same-tick
-- mail stays pending until the start, retirement or exclusive expiry.
data Intake = KeepOpen | PauseFresh deriving (Eq,Show)
data Opportunity = Opportunity
  { dispatchTarget :: EffectId, throughSequence :: Natural
  , opportunityEnd :: Time, intake :: Intake
  } deriving (Eq,Show)

opportunity :: View (Session i s e a err r) a -> Maybe Opportunity
opportunity (View _ db) = activeSlot db

activeSlot :: DB (Session i s e a err r) a -> Maybe Opportunity
activeSlot db = do
  slot <- reserved db
  let k = dispatchTarget slot
      run = snapshot (current db)
  if isWaiting run && wall db < opportunityEnd slot &&
     (any ((==k) . fst) (ready run) || any ((==k) . effectId . fst) (pendingDispatch run))
    then Just slot else Nothing
  where
    isWaiting run = case status run of Waiting _ -> True; _ -> False

-- The same-tick mode expires on a tick change. Advancing logical time
-- beyond already-admitted mail would make replay impossible. A longer
-- reservation therefore needs explicit, visible backpressure.
requestDispatch :: Store (Session i s e a err r) a -> Intake -> EffectId -> Time
                -> IO (Either AcquireError Opportunity)
requestDispatch store policy target duration = modifyStore store $ \db ->
  let slot = Opportunity target (lastSequence (mailbox db)) (wall db + duration) policy
      next = db { reserved = Just slot, mailVersion = mailVersion db + 1 }
  in case activeSlot db of
    Just old | dispatchTarget old == target && intake old == policy -> (db,Right old)
             | otherwise -> (db,Left Busy)
    Nothing | duration == 0 || (policy == KeepOpen && duration /= 1) -> (db,Left BadDuration)
            | isNothing (activeSlot next) -> (db,Left Missing)
            | otherwise -> (next,Right slot)

-- There is no head-of-line bypass. All earlier entries, including rejected
-- ones, and all due timers must have been accounted for at authorization.
front :: DB (Session i s e a err r) a -> Maybe EffectId
front db = do
  slot <- activeSlot db
  let precedes (Entry _ _ pos _) = sequenceNo pos <= throughSequence slot
      prior = maybe False precedes (firstPending (mailbox db))
  if prior || any ((<= wall db) . fst) (timers (snapshot (current db)))
    then Nothing else Just (dispatchTarget slot)

blockedByQueue :: DB (Session i s e a err r) a -> EffectId -> Bool
blockedByQueue db target = case activeSlot db of
  Nothing -> hasPending db
  Just _ -> front db /= Just target

firstPending :: Inbox e err r -> Maybe (Entry e err r)
firstPending = find (\(Entry _ _ _ result) -> isNothing result) . entries

hasPending :: DB (Session i s e a err r) a -> Bool
hasPending = not . isNothing . firstPending . mailbox

-- Timer IDs already include the run and a single-use effect identity
-- (including attempt number for response timeouts).
resolution :: Trigger -> Inbox e err r -> Maybe (Resolution err r)
resolution (Due k) box = Right <$> lookup k (fired box)
resolution (Message key) box = case find matches (entries box) of
  Just (Entry _ _ _ result) -> result
  Nothing -> Nothing
  where matches (Entry k _ _ _) = k == key

lookupReceipt :: Store (Session i s e a err r) a -> Trigger -> IO (Maybe (Resolution err r))
lookupReceipt store trigger = do
  View _ db <- readView store
  pure (resolution trigger (mailbox db))

-- All paths guard the workflow revision. Controls, ordered messages
-- and timers have different additional preconditions.
publish :: (DB (Session i s e a err r) a -> Bool)
        -> View (Session i s e a err r) a
        -> (DB (Session i s e a err r) a -> DB (Session i s e a err r) a)
        -> Commit err r -> Proposal err r
publish valid (View store before) update result = Proposal $ modifyStore store $ \live ->
  if revision (snapshot (current live)) /= revision (snapshot (current before)) || not (valid live)
  then (live,Reload)
  else (withRetirements live (update live),result)

withRetirements :: DB (Session i s e a err r) a -> DB (Session i s e a err r) a
                -> DB (Session i s e a err r) a
withRetirements old new = new { mailbox = box { retired = gone ++ retired box }
                              , reserved = activeSlot new }
  where
    box = mailbox new
    remaining = map snd (timers (snapshot (current new)))
    gone = [k | (_,k) <- timers (snapshot (current old)), k `notElem` remaining,
                isNothing (lookup k (fired box))]

-- Evaluate pure workflow code before entering the atomic write. The
-- caller supplies how this exact result changes the inbox.
prepare :: Eq e => View (Session i s e a err r) a -> Input e
        -> (Receipt err r -> Inbox e err r -> Inbox e err r)
        -> Either (Error err) (Proposal err r)
prepare view@(View _ db) = prepareWith unchanged view
  where unchanged live = wall live == wall db && mailVersion live == mailVersion db

prepareWith :: Eq e => (DB (Session i s e a err r) a -> Bool)
            -> View (Session i s e a err r) a -> Input e
            -> (Receipt err r -> Inbox e err r -> Inbox e err r)
            -> Either (Error err) (Proposal err r)
prepareWith valid view@(View _ db) input record = do
  (next,handoff) <- advance (current db) input
  let run = snapshot next
  additions <- case handoff of
    Nothing -> Right []
    Just x -> case (lookup x (pendingDispatch run), requestContract (effectId x) run) of
      (Just a,Just (policy,limit)) -> Right [Job x a policy limit Pending]
      _ -> Left NotReady
  let receipt = Receipt (revision run) (dispositionOf run) handoff
      stillActive (Job x _ _ _ _) = currentJob run x
      installTurn live = live { current = next, mailbox = record receipt (mailbox live)
                              , jobs = additions ++ filter stillActive (jobs live) }
  pure (publish valid view installTurn (Saved receipt))

-- Only local controls use this path. Incoming messages and timers are
-- selected by nextTurn. Dispatch authority still requires a current lease.
propose :: Eq e => View (Session i s e a err r) a -> Command e
        -> Either (Error err) (Proposal err r)
propose _ BeginDispatch {} = Left LeaseRequired
propose _ Reply {} = Left RequiresInbox
propose _ Signal {} = Left RequiresInbox
propose _ Fire {} = Left RequiresInbox
propose view@(View _ db) cmd
  | Claim k <- cmd, front db == Just k =
      prepareWith (\live -> wall live == wall db && front live == Just k)
        view (At (wall db) cmd) (const id)
  | Just _ <- front db = Left TurnPending
  | hasPending db = Left TurnPending
  | (due,k):_ <- timers (inspect view), due <= wall db = Left (TimerOverdue k)
  | otherwise = prepare view (At (wall db) cmd) (const id)

-- A pure selection used both for planning and for revalidation.
winner :: DB (Session i s e a err r) a -> Maybe (Trigger,Input e)
winner db = case timers (snapshot (current db)) of
  (due,k):_ | due <= wall db && maybe True (due <=) firstTime ->
    Just (Due k, At due (Fire k))
  _ | Just _ <- front db -> Nothing
    | Just (Entry key msg pos _) <- pending ->
        Just (Message key, At (admittedAt pos) (incomingCommand msg))
    | otherwise -> Nothing
  where
    pending = firstPending (mailbox db)
    firstTime = (\(Entry _ _ pos _) -> admittedAt pos) <$> pending

-- A proposal must still address the live head. An appended tail cannot
-- replace it. The saved update merges into the LIVE mailbox and relay.
nextTurn :: Eq e => View (Session i s e a err r) a
         -> Either (Error err) (Maybe (Trigger, Proposal err r))
nextTurn view@(View _ db) = case winner db of
  Nothing -> Right Nothing
  Just (trigger,input) -> do
    let matches live = (fst <$> winner live) == Just trigger
    plan <- case trigger of
      Due k -> prepareWith matches view input $ \receipt box ->
        box { fired = (k,receipt) : fired box }
      Message key ->
        let mark result box = box { entries = map replace (entries box) }
              where replace row@(Entry k body stamp _)
                      | k == key = Entry k body stamp (Just result)
                      | otherwise = row
            reject err live = live { mailbox = mark (Left err) (mailbox live)
                                   , mailVersion = mailVersion live + 1 }
        in case prepareWith matches view input (mark . Right) of
          Left err | terminalInput err -> Right (publish matches view (reject err) (Skipped err))
                   | otherwise -> Left err
          Right candidate -> Right candidate
    Right (Just (trigger,plan))

-- Never turn an internal scheduler error into a permanent input rejection.
terminalInput :: Error err -> Bool
terminalInput err = case err of
  Rejected _ -> True
  NotListening -> True
  NotInFlight -> True
  Closed -> True
  Conflict -> True
  Duplicate -> True
  NotReady -> True
  ExecutionPossible -> True
  _ -> False

-- Observing is read-only. Missing evidence is never proof of rollback.
data MessageState err r = NotObserved | MessagePending Position | Settled Position (Resolution err r)
  deriving (Eq,Show)
data TimerState err r = TimerUnknown | TimerScheduled Time | Superseded | Fired (Receipt err r)
  deriving (Eq,Show)

readMessage :: Store (Session i s e a err r) a -> MessageKey -> IO (MessageState err r)
readMessage store key = do
  View _ db <- readView store
  pure $ case find (\(Entry k _ _ _) -> k == key) (entries (mailbox db)) of
    Nothing -> NotObserved
    Just (Entry _ _ pos result) -> maybe (MessagePending pos) (Settled pos) result

readTimer :: Store (Session i s e a err r) a -> TimerId -> IO (TimerState err r)
readTimer store k = do
  view@(View _ db) <- readView store
  let box = mailbox db
  pure $ case lookup k (fired box) of
    Just receipt -> Fired receipt
    Nothing | k `elem` retired box -> Superseded
            | otherwise -> maybe TimerUnknown (TimerScheduled . fst) (find ((==k) . snd) (timers (inspect view)))

-- The caller owns the worker loop. No hidden retries, sleeps or callbacks.
data Write a = Acknowledged a | DefinitelyAborted | InDoubt deriving (Eq,Show)
data Checkpoint = Checkpoint RunId Trigger deriving (Eq,Show)
data Progress err r = Idle | DispatchReady EffectId | Advanced Trigger (Resolution err r)
                    | Contended | SchedulerError (Error err)
                    | Aborted Checkpoint | Paused Checkpoint deriving (Eq,Show)
data DriveResult err r = Reached (Resolution err r) | Inactive | BudgetExhausted
                       | NeedsDispatch EffectId | DriveError (Error err) deriving (Eq,Show)

-- An adapter submits at most one write. If its answer is lost, the
-- checkpoint identifies the actual head, even when chasing a later target.
type Submit err r = IO (Commit err r) -> IO (Write (Commit err r))

stepStore :: Eq e => Submit err r -> View (Session i s e a err r) a -> IO (Progress err r)
stepStore submit view@(View (Store rid _) db) = case nextTurn view of
  Left err -> pure (SchedulerError err)
  Right Nothing -> pure (maybe Idle DispatchReady (front db))
  Right (Just (key,plan)) -> do
    outcome <- submit (commit plan)
    let ref = Checkpoint rid key
    pure $ case outcome of
      Acknowledged (Saved receipt) -> Advanced key (Right receipt)
      Acknowledged (Skipped err) -> Advanced key (Left err)
      Acknowledged Reload -> Contended
      DefinitelyAborted -> Aborted ref
      InDoubt -> Paused ref

driveOneWith :: Eq e => Submit err r -> Store (Session i s e a err r) a -> IO (Progress err r)
driveOneWith submit store = readView store >>= stepStore submit

driveOne :: Eq e => Store (Session i s e a err r) a -> IO (Progress err r)
driveOne = driveOneWith (fmap Acknowledged)

-- Check evidence even with zero budget. A lost race costs one attempt.
driveUntil :: Eq e => Store (Session i s e a err r) a -> Natural -> Trigger -> IO (DriveResult err r)
driveUntil store budget key = do
  view@(View _ db) <- readView store
  let box = mailbox db
      outstanding = case key of
        Message wanted -> any (\(Entry k _ _ _) -> k == wanted) (entries box)
        Due timer -> any (\(t,k) -> k == timer && t <= wall db) (timers (inspect view))
  case resolution key box of
    Just receipt -> pure (Reached receipt)
    Nothing | not outstanding -> pure Inactive
            | budget == 0 -> pure BudgetExhausted
            | otherwise -> do
                result <- stepStore (fmap Acknowledged) view
                case result of
                  SchedulerError err -> pure (DriveError err)
                  DispatchReady k -> pure (NeedsDispatch k)
                  Idle -> pure Inactive
                  _ -> driveUntil store (budget-1) key

-- Compatibility helpers for the earlier, explicitly ordered simulations.
simulate :: Eq e => View (Session i s e a err r) a -> Command e
         -> Either (Error err) (Proposal err r)
simulate _ BeginDispatch {} = Left LeaseRequired
simulate view@(View _ db) cmd
  | managed db = Left RequiresInbox
  | otherwise = prepare view (At logical cmd) (const id)
  where logical = case (cmd,timers (inspect view)) of
          (Fire k,(due,first):_) | k == first && due < wall db -> due
          _ -> wall db

simulateTimers :: Eq e => Store (Session i s e a err r) a -> IO (Either (Error err) [Receipt err r])
simulateTimers store = loop []
  where
    loop receipts = do
      view <- readView store
      case timers (inspect view) of
        (due,k):_ | due < observedAt view -> case simulate view (Fire k) of
          Left err -> pure (Left err)
          Right candidate -> do
            result <- commit candidate
            case result of
              Reload -> loop receipts
              Saved receipt -> loop (receipt:receipts)
              Skipped err -> pure (Left err)
        _ -> pure (Right (reverse receipts))

commit :: Proposal err r -> IO (Commit err r)
commit (Proposal write) = write

currentJob :: Run s e a err r -> Attempt -> Bool
currentJob run x = case lookup (effectId x) (lifecycle run) of
  Just (Claimed y) -> x == y
  Just (RetryPending y _) -> x == y
  Just (PossibleExecution y _) -> x == y
  _ -> False

-- No fresh starts past the send cutoff or a pending earlier workflow turn.
data TimerOrder = TimerFirst | LegacyTie deriving Eq

managed :: DB (Session i s e a err r) a -> Bool
managed db = lastSequence (mailbox db) /= 0 || not (null (fired (mailbox db))) ||
             not (isNothing (reserved db))

eligible :: TimerOrder -> Time -> Run s e a err r -> Attempt -> SendBy -> Bool
eligible order t run x limit = case status run of
  Waiting _ -> currentJob run x && all (inTime . fst) (timers run)
    && withinLimit && withinReply
  _ -> False
  where
    inTime due = case order of TimerFirst -> t < due; LegacyTie -> t <= due
    withinLimit = case limit of NoLimit -> True; Before deadline -> t < deadline
    withinReply = case lookup (effectId x) (lifecycle run) of
      Just (PossibleExecution _ (Just due)) -> t < due
      _ -> True

-- Atomic transition on one named row. Missing or retired attempts cannot
-- reappear via an old lease. An unbounded generation never resets on retry.
change :: Store (Session i s e a err r) a -> Maybe (TimerOrder,b) -> Attempt -> b
       -> (Time -> Session i s e a err r -> Natural -> Job a -> Maybe (Session i s e a err r, Natural, RowState, b))
       -> IO b
change store blocked target refused f = modifyStore store $ \db ->
  let t = wall db
      n = fence db
      run = current db
      rows = jobs db
  in case blocked of
    Just (order,busy) | (order == LegacyTie && managed db) || blockedByQueue db (effectId target) -> (db,busy)
    _ -> case break (\(Job x _ _ _ _) -> x == target) rows of
      (prefix, job@(Job x a policy limit _) : rest)
        | Just (updated, next, st, result) <- f t run n job ->
          (withRetirements db (db { fence = next, current = updated,
               jobs = prefix ++ Job x a policy limit st : rest }), result)
      _ -> (db, refused)

acquire :: Eq e => Store (Session i s e a err r) a -> Worker -> Attempt -> Time
        -> IO (Either AcquireError (Lease a))
acquire = acquireWith TimerFirst

simulateAcquire :: Eq e => Store (Session i s e a err r) a -> Worker -> Attempt -> Time
                -> IO (Either AcquireError (Lease a))
simulateAcquire store worker x duration = do
  View _ db <- readView store
  if lastSequence (mailbox db) /= 0 || not (null (fired (mailbox db)))
    then pure (Left WindowClosed)
    else acquireWith LegacyTie store worker x duration

acquireWith :: Eq e => TimerOrder -> Store (Session i s e a err r) a -> Worker -> Attempt -> Time
            -> IO (Either AcquireError (Lease a))
acquireWith _ _ _ _ 0 = pure (Left BadDuration)
acquireWith order store worker x duration =
  change store (Just (order,Left WorkPending)) x (Left Missing) takeRow
  where
    takeRow t session n (Job _ _ policy limit st)
      | st == Delivered = Nothing
      | not (eligible order t (snapshot session) x limit) = refuse WindowClosed
      | otherwise = case st of
          Leased _ _ end | t < end -> refuse Busy
          Sending _ _ end | t < end -> refuse Busy
          Sending {} | repeatRule policy == NoRepeat -> refuse NeedsReview
          _ -> let token = Fence (n+1)
                   end = t + duration
                   grant = Grant worker token end
               in Just (session, n+1, Leased worker token end, Right (ticket order store x grant))
      where
        refuse err = Just (session, n, st, Left err)

-- One check before the callback and another at completion. The callback
-- runs outside the transaction and may outlive the lease. A crash or
-- exception leaves Sending in place, never a new unguarded permit.
ticket :: Eq e => TimerOrder -> Store (Session i s e a err r) a -> Attempt -> Grant -> Lease a
ticket order store x (Grant worker token end) = Lease $ \sendTo -> do
  started <- change store (Just (order,Nothing)) x Nothing $ \t session n (Job _ a _ limit st) ->
    if t >= end || st /= Leased worker token end || not (eligible order t (snapshot session) x limit)
      then Nothing
      else do
        -- Takeover of an exposed repeatable attempt keeps its original timer.
        -- The first start of each attempt races Cancel on the SAME revision.
        next <- case lookup (effectId x) (lifecycle (snapshot session)) of
          Just (PossibleExecution _ _) -> Just session
          _ -> case advance session (At t (BeginDispatch (effectId x) (attemptNumber x))) of
            Right (updated,Nothing) -> Just updated
            _ -> Nothing
        Just (next, n, Sending worker token end, Just (Delivery x token a))
  case started of
    Nothing -> pure NotStarted
    Just message -> do
      ack <- sendTo message
      change store Nothing x (LostAuthority ack) $ \t session n (Job _ _ _ _ st) ->
        if t >= end || st /= Sending worker token end then Nothing
        else case ack of
          Accepted -> Just (session, n, Delivered, Recorded)
          _ -> Just (session, n, st, Unconfirmed ack)

dispatch :: Lease a -> (Delivery a -> IO Ack) -> IO Outcome
dispatch (Lease f) = f
