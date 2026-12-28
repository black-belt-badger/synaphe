-- | Pure, single-writer semantics. A claim only queues an attempt.
-- Reconstructing a history never returns a delivery to the caller.
module Synaphe.Deterministic.Internal where

import Control.Monad (foldM)
import Data.List (sort,sortOn)
import qualified Data.Map.Strict as Map
import Numeric.Natural (Natural)
import Synaphe

-- The reference registry allocates a sequence within a host-owned namespace.
-- Keep explicit simulation IDs disjoint from registered IDs.
data RunId = RunId Natural | RegisteredRun String Natural deriving (Eq, Ord, Show)
data EffectId = EffectId RunId Label deriving (Eq, Ord, Show)
data Attempt = Attempt EffectId Natural deriving (Eq, Ord, Show)
-- A label identifies the request, an activation identifies one continuous
-- interval of eligibility. Reusing an absolute deadline cannot revive an ID.
data TimerKind = Limit EffectId | Response Attempt | Clock EffectId
  deriving (Eq, Ord, Show)
data TimerId = TimerId TimerKind Natural deriving (Eq, Ord, Show)

timerKind :: TimerId -> TimerKind
timerKind (TimerId kind _) = kind

armedAt :: TimerId -> Natural
armedAt (TimerId _ born) = born

label :: EffectId -> Label
label (EffectId _ k) = k

effectId :: Attempt -> EffectId
effectId (Attempt k _) = k

attemptNumber :: Attempt -> Natural
attemptNumber (Attempt _ n) = n

data Input e = At Time (Command e) deriving (Eq, Show)
data Command e = Claim EffectId | Retry Attempt | Reply EffectId e
               | BeginDispatch EffectId Natural | Cancel EffectId
               | Fire TimerId | Signal EffectId e deriving (Eq, Show)

data Violation = Reused Label | InvalidLabel | EmptyWait | InvalidDuration Label
               | Unresolved Label | CannotSettle Label | InvalidEvidence Label
               | CannotWithdraw Label | WrongCleanup Label | UnsupportedPolicy Label Policy Policy
  deriving (Eq, Show)
data Fault err = InternalRejection err | InvalidDecision Violation deriving (Eq, Show)
data Status s err r = Waiting s | Finished r | Faulted s (Fault err) deriving (Eq, Show)
data Error err = Closed | ClockReversed | TimerOverdue TimerId | TooEarly
               | UnknownTimer | NotReady | PastLimit | NotInFlight | NotListening
               | ExecutionPossible | LeaseRequired | RequiresInbox | TurnPending
               | Duplicate | Conflict | StaleAttempt | RetryForbidden
               | Rejected err | InvalidStart Violation
               | WrongDefinition Definition Definition | Diverged Natural
  deriving (Eq, Show)

-- | The outcome of this exact turn survives later changes to the store.
data Disposition err r = Continuing | Completed r | DefinitionFault (Fault err)
  deriving (Eq, Show)

dispositionOf :: Run s e a err r -> Disposition err r
dispositionOf run = case status run of
  Waiting _ -> Continuing
  Finished r -> Completed r
  Faulted _ f -> DefinitionFault f

-- | The final disposition remains inspectable after completion.
-- A new retry is still exposed to earlier attempts of this logical effect.
data Phase e = Queued | Claimed Attempt | RetryPending Attempt Attempt
             | PossibleExecution Attempt (Maybe Time) | Uncertain Attempt
             | Scheduled Time | Listening | Answered e | Resolved e
             | Elapsed | Unsent | Withdrawn | Detached
  deriving (Eq, Show)

data Entry a e = Entry EffectId (Effect a e) (Phase e) deriving (Eq, Show)
-- Keep retired labels for exact duplicate answers and Reused checks. Most
-- decisions inspect only live entries, in their original installation order.
data Entries a e = Entries !(Map.Map EffectId (Natural,Entry a e))
                           !(Map.Map Natural (Entry a e)) deriving Eq

allEntries :: Entries a e -> [Entry a e]
allEntries (Entries byId _) = map snd (sortOn fst (Map.elems byId))

instance (Show a, Show e) => Show (Entries a e) where
  showsPrec n = showsPrec n . allEntries

liveEntries :: Run s e a err r -> [Entry a e]
liveEntries run = case entries run of Entries _ live -> Map.elems live

data Run s e a err r = Run
  { owner :: RunId, clock :: Time, version :: Natural
  , position :: Status s err r, entries :: !(Entries a e), activations :: [(TimerKind,Natural)]
  } deriving (Eq, Show)

-- | Each accepted input retains its expected decision, including new intents,
-- payloads and policy. A host should retain only trusted, ordered histories.
data Turn s e a err r = Turn Natural (Input e) (Disposition err r) (Maybe (Either err (Decision s e a r)))
  deriving (Eq, Show)
data History i s e a err r = History Definition RunId Time i (Decision s e a r)
                                     [Turn s e a err r] deriving (Eq, Show)
data Session i s e a err r = Session (Workflow i s e a err r) (Run s e a err r)
                                     Time i (Decision s e a r) [Turn s e a err r]

snapshot :: Session i s e a err r -> Run s e a err r
snapshot (Session _ run _ _ _ _) = run

history :: Session i s e a err r -> History i s e a err r
history (Session wf run t i initial logRev) =
  History (definition wf) (owner run) t i initial (reverse logRev)

-- Access the new witness without reversing the entire history.
latestTurn :: Session i s e a err r -> Maybe (Turn s e a err r)
latestTurn (Session _ _ _ _ _ (t:_)) = Just t
latestTurn _ = Nothing

status :: Run s e a err r -> Status s err r
status = position

revision :: Run s e a err r -> Natural
revision = version

now :: Run s e a err r -> Time
now = clock

lifecycle :: Run s e a err r -> [(EffectId,Phase e)]
lifecycle run = [(k,p) | Entry k _ p <- allEntries (entries run)]

ready :: Run s e a err r -> [(EffectId,a)]
ready run = [(k,a) | Waiting _ <- [status run], Entry k (Request _ _ a limit _) Queued <- liveEntries run,
                      eligible limit]
  where
    eligible NoLimit = True
    eligible (Before t) = now run < t

active :: Phase e -> Maybe Attempt
active (Claimed x) = Just x
active (RetryPending _ previous) = Just previous
active (PossibleExecution x _) = Just x
active (Uncertain x) = Just x
active _ = Nothing

-- A fresh claim has no exposure. An unstarted retry can still get a late reply.
exposed :: Phase e -> Bool
exposed (RetryPending _ _) = True
exposed (PossibleExecution _ _) = True
exposed (Uncertain _) = True
exposed _ = False

pendingAttempt :: Phase e -> Maybe Attempt
pendingAttempt (Claimed x) = Just x
pendingAttempt (RetryPending x _) = Just x
pendingAttempt _ = Nothing

pendingDispatch :: Run s e a err r -> [(Attempt,a)]
pendingDispatch run = [(x,a) | Entry _ (Request _ _ a _ _) p <- liveEntries run,
                       Just x <- [pendingAttempt p]]

inFlight :: Run s e a err r -> [(Attempt,a)]
inFlight run = [(x,a) | Entry _ (Request _ _ a _ _) p <- liveEntries run, exposed p, Just x <- [active p]]

listeners :: Run s e a err r -> [EffectId]
listeners run = [k | Waiting _ <- [status run], Entry k _ Listening <- liveEntries run]

timers :: Run s e a err r -> [(Time,TimerId)]
timers run = [(due,TimerId kind (Map.findWithDefault (version run) kind births))
             | (due,kind) <- calendar run]
  where
    births = Map.fromList (activations run)

-- A live effect contributes at most one timer of each kind. Preserve the
-- original birth only while BOTH its identity and absolute deadline match.
-- Share the old calendar across the entire turn, retaining calendar order.
arm :: Run s e a err r -> Run s e a err r -> Run s e a err r
arm old new = new { activations = [(kind,birth due kind) | (due,kind) <- calendar new] }
  where
    previous = Map.fromList [((due,timerKind ref),armedAt ref) | (due,ref) <- timers old]
    birth due kind = Map.findWithDefault (version new) (due,kind) previous

requestSpec :: EffectId -> Run s e a err r -> Maybe (a,Policy,SendBy,ReplyTimeout)
requestSpec key run = case findEntry key run of
  Just (Request _ policy a limit timeout,_) -> Just (a,policy,limit,timeout)
  _ -> Nothing

calendar :: Run s e a err r -> [(Time,TimerKind)]
calendar run = case status run of
  Waiting _ -> sort (concatMap times (liveEntries run))
  _ -> []
  where
    times (Entry k (Request _ _ _ (Before t) _) Queued) = [(t,Limit k)]
    times (Entry k (Request _ _ _ (Before t) _) (Claimed _)) = [(t,Limit k)]
    times (Entry k (Request _ _ _ (Before t) _) (RetryPending _ _)) = [(t,Limit k)]
    times (Entry _ _ (PossibleExecution x (Just due))) = [(due,Response x)]
    times (Entry k _ (Scheduled t)) = [(t,Clock k)]
    times _ = []

findEntry :: EffectId -> Run s e a err r -> Maybe (Effect a e,Phase e)
findEntry k run = do
  let Entries byId _ = entries run
  (_,Entry _ a p) <- Map.lookup k byId
  pure (a,p)

setPhase :: EffectId -> Phase e -> Run s e a err r -> Run s e a err r
setPhase k next run = case Map.lookup k byId of
  Nothing -> run
  Just (i,Entry _ a _) ->
    let updated = Entry k a next
        remaining = if isLive next then Map.insert i updated live else Map.delete i live
    in run { entries = Entries (Map.insert k (i,updated) byId) remaining }
  where
    Entries byId live = entries run

isLive :: Phase e -> Bool
isLive Queued = True
isLive (Claimed _) = True
isLive (RetryPending _ _) = True
isLive (PossibleExecution _ _) = True
isLive (Uncertain _) = True
isLive (Scheduled _) = True
isLive Listening = True
isLive (Answered _) = False
isLive (Resolved _) = False
isLive Elapsed = False
isLive Unsent = False
isLive Withdrawn = False
isLive Detached = False

-- Optional sibling cleanup may find that a branch never ran or already
-- closed. A target of the wrong kind is always a definition error.
clean :: (a -> e -> Bool) -> Run s e a err r -> Cleanup e -> Either Violation (Run s e a err r)
clean valid run op = case op of
  Disarm l -> case entry l of
    Just (After {},Scheduled _) -> retire l Withdrawn
    Just (After {},_) -> unchanged
    Nothing -> unchanged
    _ -> Left (WrongCleanup l)
  StopListening l -> case entry l of
    Just (Listen _,Listening) -> retire l Withdrawn
    Just (Listen _,_) -> unchanged
    Nothing -> unchanged
    _ -> Left (WrongCleanup l)
  Detach l -> case entry l of
    Just (Request _ (Policy MayDetach _) _ _ _,p)
      | unused p -> retire l Withdrawn
      | exposed p -> retire l Detached
      | otherwise -> unchanged
    Nothing -> unchanged
    _ -> Left (WrongCleanup l)
  WithdrawUnstarted l -> case entry l of
    Just (Request {},p) | unused p -> retire l Withdrawn
    _ -> Left (CannotWithdraw l)
  Settle l evidence -> case entry l of
    Just (Request _ _ action _ _,p) | exposed p ->
      if valid action evidence then retire l (Resolved evidence)
      else Left (InvalidEvidence l)
    _ -> Left (CannotSettle l)
  where
    entry l = findEntry (EffectId (owner run) l) run
    retire l p = Right (setPhase (EffectId (owner run) l) p run)
    unchanged = Right run

unused :: Phase e -> Bool
unused Queued = True
unused (Claimed _) = True
unused _ = False

install :: Workflow i s e a err r -> Run s e a err r -> Effect a e -> Either Violation (Run s e a err r)
install wf run effect = case effect of
  Request l requested action _ _
    | let available = capabilities wf action, not (supports available requested) ->
        Left (UnsupportedPolicy l requested available)
  Request l _ _ _ (Within 0) -> Left (InvalidDuration l)
  Request l _ _ (Before limit) _ | limit < now run -> Left (InvalidDuration l)
  Request l _ _ _ _ -> add l Queued
  After l 0 -> Left (InvalidDuration l)
  After l delay -> add l (Scheduled (now run + delay))
  Listen l -> add l Listening
  Clean op -> clean (settles wf) run op
  where
    add l@(Label name) p
      | null name = Left InvalidLabel
      | Just _ <- findEntry k run = Left (Reused l)
      | otherwise = Right run { entries = Entries (Map.insert k (i,item) byId) (Map.insert i item live) }
      where
        k = EffectId (owner run) l
        item = Entry k effect p
        Entries byId live = entries run
        i = fromIntegral (Map.size byId)

apply :: Workflow i s e a err r -> Run s e a err r -> Decision s e a r -> Either Violation (Run s e a err r)
apply wf run (Await s effects) = do
  next <- foldM (install wf) (run { position = Waiting s }) effects
  if null (ready next) && null (pendingDispatch next) && null (inFlight next) && null (timers next) && null (listeners next)
    then Left EmptyWait else Right next
apply wf run (Complete r) = apply wf run (Finish r [])
apply wf run (Finish r ops) = do
  -- Validate the complete candidate before publishing any cleanup. Only
  -- local waits and detachable requests can be retired implicitly.
  cleaned <- foldM (clean (settles wf)) run ops
  done <- foldM close cleaned (liveEntries cleaned)
  Right done { position = Finished r }
  where
    close acc (Entry k spec p) = case spec of
      Request _ (Policy MayDetach _) _ _ _ -> clean (settles wf) acc (Detach (label k))
      Request {} | unused p || exposed p -> Left (Unresolved (label k))
      After {} -> clean (settles wf) acc (Disarm (label k))
      Listen {} -> clean (settles wf) acc (StopListening (label k))
      _ -> Right acc

start :: Workflow i s e a err r -> RunId -> Time -> i
      -> Either (Error err) (Session i s e a err r)
start wf rid t i = do
  initial <- either (Left . Rejected) Right (initialise wf t i)
  let initialStatus = case initial of
        Await s _ -> Waiting s
        Complete r -> Finished r
        Finish r _ -> Finished r
  run <- either (Left . InvalidStart) Right (apply wf (Run rid t 0 initialStatus (Entries Map.empty Map.empty) []) initial)
  pure (Session wf (arm run run) t i initial [])

-- | Only Claim or Retry returns an attempt identifier. Retry retains
-- the business payload and increments the attempt under the same effect ID.
advance :: Eq e => Session i s e a err r -> Input e
        -> Either (Error err) (Session i s e a err r,Maybe Attempt)
advance (Session wf run t0 i initial logRev) input@(At t cmd)
  | t < now run = Left ClockReversed
  | Waiting _ <- status run, (due,k):_ <- timers run, t > due = Left (TimerOverdue k)
  | otherwise = case cmd of
      Reply k e -> answer False k e
      Signal k e -> answer True k e
      _ | not open -> Left Closed
      Claim k -> case findEntry k run of
        Just (Request _ _ _ limit _,Queued) -> queue Claimed (Attempt k 1) limit
        _ -> Left NotReady
      Retry old@(Attempt k n) -> case findEntry k run of
        Just (Request _ p _ limit _,state) | active state == Just old ->
          case state of
            _ | repeatRule p == NoRepeat -> Left RetryForbidden
            PossibleExecution {} -> queue (\new -> RetryPending new old) (Attempt k (n+1)) limit
            Uncertain {} -> queue (\new -> RetryPending new old) (Attempt k (n+1)) limit
            _ -> Left NotReady
        _ -> Left StaleAttempt
      -- A trusted observation in replay. In the runtime only dispatch can
      -- record it, atomically with consuming a current lease.
      BeginDispatch k n -> case findEntry k run of
        Just (Request _ _ _ limit timeout,p)
          | let x = Attempt k n, pendingAttempt p == Just x ->
            case limit of
              Before end | t >= end -> Left PastLimit
              _ -> commit (setPhase k (PossibleExecution x (dueAt timeout)) current) Nothing Nothing
        _ -> Left StaleAttempt
      Cancel k -> case findEntry k run of
        Just (Request _ _ a _ _,p) -> case p of
          Queued -> withdraw k a
          Claimed _ -> withdraw k a
          _ | exposed p -> Left ExecutionPossible
          _ -> Left NotReady
        _ -> Left NotReady
      Fire timer -> case lookup timer [(x,d) | (d,x) <- timers run] of
        Nothing -> Left UnknownTimer
        Just due | t < due -> Left TooEarly
        Just _ -> fire timer
  where
    open = case status run of Waiting _ -> True; _ -> False
    current = run { clock = t, version = revision run + 1 }
    commit next decision delivery =
      let turn = Turn (revision next) input (dispositionOf next) decision
      in Right (Session wf (arm run next) t0 i initial (turn:logRev),delivery)
    queue phase x limit
      | Before deadline <- limit, t >= deadline = Left PastLimit
      | otherwise = commit (setPhase (effectId x) (phase x) current) Nothing (Just x)
    -- The application must accept cancellation, e.g. by arranging a release.
    withdraw k a = decide False (setPhase k Withdrawn current) (Cancelled (label k) a)
    dueAt NoTimeout = Nothing
    dueAt (Within ticks) = Just (t+ticks)
    decide internal updated cause = case status run of
      Waiting s ->
        let decision = react wf t s cause
            fault f = commit (updated { position = Faulted s f }) (Just decision) Nothing
        in case decision of
          Left err | internal -> fault (InternalRejection err)
                   | otherwise -> Left (Rejected err)
          Right d -> case apply wf updated d of
            Left err -> fault (InvalidDecision err)
            Right next -> commit next (Just decision) Nothing
      _ -> Left Closed
    answer signal k e = case findEntry k run of
      Just (spec,p) -> case (signal,spec,p) of
        (False,Request _ _ a _ _,_) | exposed p ->
          decide False (setPhase k (Answered e) current) (Answer (label k) a e)
        (True,Listen _,Listening) -> decide False (setPhase k (Answered e) current) (Signalled (label k) e)
        (False,Request {},Answered old) -> prior old
        (False,Request {},Resolved old) -> prior old
        (True,Listen _,Answered old) -> prior old
        _ -> unavailable
      Nothing -> unavailable
      where
        prior old = if e == old then Left Duplicate else Left Conflict
        unavailable | not open = Left Closed
                    | signal = Left NotListening
                    | otherwise = Left NotInFlight
    expireFresh k a = decide True (setPhase k Unsent current) (Expired (label k) a)
    fire timer = case timerKind timer of
      Clock k -> decide True (setPhase k Elapsed current) (Alarm (label k))
      Limit k -> case findEntry k run of
        Just (Request _ _ a _ _,p) -> case p of
          Queued -> expireFresh k a
          Claimed _ -> expireFresh k a
          RetryPending _ prior -> decide True (setPhase k (Uncertain prior) current) (RetryExpired (label k) a)
          _ -> Left UnknownTimer
        _ -> Left UnknownTimer
      Response x -> let k = effectId x in case findEntry k run of
        Just (Request _ _ a _ _,_) ->
          decide True (setPhase k (Uncertain x) current) (TimedOut (label k) a)
        _ -> Left UnknownTimer

-- | Validate accepted decisions as well as definition identity. Replay yields
-- no handoff, even when the last input was a claim.
replayTurns :: (Eq s,Eq e,Eq a,Eq err,Eq r) => Session i s e a err r -> [Turn s e a err r]
       -> Either (Error err) (Session i s e a err r)
replayTurns = foldM verify
  where
    verify session turn@(Turn n input _ _) = case advance session input of
      Right (next@(Session _ _ _ _ _ (observed:_)),_) | observed == turn -> Right next
      _ -> Left (Diverged n)

restore :: (Eq s,Eq e,Eq a,Eq err,Eq r) => Workflow i s e a err r -> History i s e a err r
        -> Either (Error err) (Session i s e a err r)
restore wf (History def rid t i expected turns)
  | def /= definition wf = Left (WrongDefinition def (definition wf))
  | otherwise = do
      session@(Session _ _ _ _ observed _) <- either (const (Left (Diverged 0))) Right (start wf rid t i)
      if expected /= observed then Left (Diverged 0) else replayTurns session turns

-- | Require the saved session to be an exact prefix of the supplied history.
resume :: (Eq i,Eq s,Eq e,Eq a,Eq err,Eq r) => Session i s e a err r -> History i s e a err r
       -> Either (Error err) (Session i s e a err r)
resume session (History def rid t i first turns)
  | def /= savedDef = Left (WrongDefinition def savedDef)
  | history session /= History def rid t i first prefix = Left (Diverged (revision (snapshot session)))
  | otherwise = replayTurns session suffix
  where
    History savedDef _ _ _ _ accepted = history session
    (prefix,suffix) = splitAt (length accepted) turns

-- | The dispatch contract belongs to the original immutable request.
requestContract :: EffectId -> Run s e a err r -> Maybe (Policy, SendBy)
requestContract k run = case findEntry k run of
  Just (Request _ policy _ limit _, _) -> Just (policy, limit)
  _ -> Nothing

-- The storage machine already retains each accepted witness in its own
-- append log. Only the internal storage path can drop the typed duplicate.
storageSession :: Session i s e a err r -> Session i s e a err r
storageSession (Session wf run t i initial _) = Session wf run t i initial []
