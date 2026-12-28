{-# LANGUAGE ExistentialQuantification, DeriveGeneric, DeriveAnyClass #-}
-- Pure transaction kernel. No scheduler threads, external IO or storage handles.
module Synaphe.Storage.Kernel where

import Control.Monad (unless)
import Data.Binary (Binary)
import Data.Foldable (toList)
import qualified Data.Sequence as Seq
import qualified Data.Map.Strict as Map
import Synaphe.Storage.Program
import Data.List (find, nub)
import GHC.Generics (Generic)
import qualified Synaphe as S
import qualified Synaphe.Deterministic.Internal as D
import Synaphe.Storage
import Synaphe.Storage.Ordering (Next(..),choose,stillWins,earliest,tie)

data Machine = forall i s e a err r. Eq e =>
  Machine (Spec i s e a err r) (Maybe (Inverse i s a err r)) (D.Session i s e a err r) !Index Image

-- Derived per-prefix state. Admission appends. Only the oldest pending
-- position can resolve, even on rejection. Materialize lists on demand.
type MailEntry = (Envelope,MailState)
data Index = Index !(Seq.Seq MailEntry) !(Map.Map Message Int) !Int ![Turn]

emptyIndex :: Index
emptyIndex = Index Seq.empty Map.empty 0 []

indexed :: Index -> Image -> Image
indexed (Index rows _ _ rev) v = v { mailbox = toList rows, turns = reverse rev }

lookupMessage :: Message -> Machine -> Maybe MailEntry
lookupMessage key (Machine _ _ _ (Index rows keys _ _) _) =
  Map.lookup key keys >>= \i -> Seq.lookup i rows

latestMessage :: Machine -> Maybe MailEntry
latestMessage (Machine _ _ _ (Index rows _ _ _) _) = Seq.lookup (Seq.length rows - 1) rows

latestWitness :: Machine -> Either Failure Turn
latestWitness (Machine _ _ _ (Index _ _ _ (t:_)) _) = Right t
latestWitness _ = Left Corrupt

-- For ordering only. Never return this view from ByRun.
front :: Machine -> Image
front (Machine _ _ _ (Index rows _ i _) v) =
  v { mailbox = maybe [] (:[]) (Seq.lookup i rows) }

image :: Machine -> Image
image (Machine _ _ _ _ v) = v

attempt :: D.Attempt -> Attempt
attempt x = Attempt (D.label (D.effectId x)) (D.attemptNumber x)

timer :: D.TimerId -> TimerRef
timer k = TimerRef kind (Rev (D.armedAt k))
  where kind = case D.timerKind k of
          D.Limit eff -> Limit (D.label eff)
          D.Response x -> Response (attempt x)
          D.Clock eff -> Alarm (D.label eff)

-- Versioned, structural decision witnesses, including payloads and policy.
decision :: Spec i s e a err r -> S.Decision s e a r -> S.Decision Frame Frame Frame Frame
decision spec d = case d of
  S.Complete r -> S.Complete (putResult spec r)
  S.Finish r xs -> S.Finish (putResult spec r) (map clean xs)
  S.Await s xs -> S.Await (putState spec s) (map encodeEffect xs)
  where
    encodeEffect (S.Request k p a l u) = S.Request k p (putAction spec a) l u
    encodeEffect (S.After k t) = S.After k t
    encodeEffect (S.Listen k) = S.Listen k
    encodeEffect (S.Clean x) = S.Clean (clean x)
    clean (S.Settle k e) = S.Settle k (putEvent spec e)
    clean (S.Detach k) = S.Detach k
    clean (S.Disarm k) = S.Disarm k
    clean (S.StopListening k) = S.StopListening k
    clean (S.WithdrawUnstarted k) = S.WithdrawUnstarted k

fault :: Spec i s e a err r -> D.Fault err -> D.Fault Frame
fault spec (D.InternalRejection e) = D.InternalRejection (putError spec e)
fault _ (D.InvalidDecision v) = D.InvalidDecision v

data Stimulus = Controlled Control | Exposed Attempt | Received Target Frame | FiredAt TimerRef
  deriving (Generic,Binary)

witness :: Spec i s e a err r -> D.Session i s e a err r -> Maybe D.Attempt -> Either Failure Turn
witness spec ses job = case D.latestTurn ses of
  Nothing -> Left Corrupt
  Just (D.Turn n (D.At t c) disposition answer) ->
      Right $ Turn (Rev n) t (frame "turn" (command c, outcome disposition, fmap result answer)) (attempt <$> job)
  where
    outcome D.Continuing = D.Continuing
    outcome (D.Completed r) = D.Completed (putResult spec r)
    outcome (D.DefinitionFault f) = D.DefinitionFault (fault spec f)
    result = either (Left . putError spec) (Right . decision spec)
    command c = case c of
      D.Claim k -> Controlled (Claim (D.label k))
      D.Retry x -> Controlled (Retry (attempt x))
      D.BeginDispatch k n -> Exposed (Attempt (D.label k) n)
      D.Reply k e -> Received (Reply (D.label k)) (putEvent spec e)
      D.Signal k e -> Received (BufferedSignal (D.label k)) (putEvent spec e)
      D.Cancel k -> Received (Cancel (D.label k)) cancelBody
      D.Fire k -> FiredAt (timer k)

-- Only terminal input refusals are persisted as negative resolutions.
rejection :: Spec i s e a err r -> D.Error err -> Either Failure Frame
rejection spec err = case err of
  D.Rejected e -> Right (frame "domain-refusal" (putError spec e))
  D.InvalidStart v -> Right (frame "invalid-start" v)
  D.Duplicate -> reason "duplicate"
  D.Conflict -> reason "conflict"
  D.Closed -> reason "closed"
  D.ExecutionPossible -> reason "execution-possible"
  D.NotInFlight -> reason "not-in-flight"
  D.NotListening -> reason "not-listening"
  D.NotReady -> reason "not-ready"
  D.StaleAttempt -> reason "stale-attempt"
  D.RetryForbidden -> reason "retry-forbidden"
  D.PastLimit -> reason "past-limit"
  _ -> Left Corrupt
  where reason = Right . flip frame ()

baseKey :: Start -> StartKey
baseKey (Start k _ _ _) = k
resources :: Start -> [Resource]
resources (Start _ _ _ rs) = rs

openRun :: Authority -> [Program] -> Run -> S.Time -> Start -> Either Failure (Either Frame Machine)
openRun (Authority auth) programs rid@(Run n) now start@(Start _ fmt body rs) =
  case filter ((==fmt) . programFormat) programs of
    [Program spec] -> startWith spec Nothing
    [Registered (Registration spec proof)] -> startWith spec (Just proof)
    _ -> Left Incompatible
  where
    startWith :: Eq e => Spec i s e a err r -> Maybe (Inverse i s a err r)
              -> Either Failure (Either Frame Machine)
    startWith spec proof = do
      input <- inputOf spec body
      unless (identify spec input == start && nub rs == rs) (Left Corrupt)
      case D.start (workflow spec) (D.RegisteredRun auth n) now input of
        Left err -> Left <$> rejection spec err
        Right ses -> do
          let D.History _ _ _ _ first _ = D.history ses
              v = Image rid start (frame "initial" (now,decision spec first)) [] (Rev 0) now
                    (SeqNo 0) (Fence 0) [] [] Nothing [] [] [] Waiting
          Right <$> project spec proof ses emptyIndex v Nothing Nothing

-- A job's membership follows workflow state. Its delivery data comes only
-- from the live host. Merge rather than rewriting the old read projection.
project :: Eq e => Spec i s e a err r -> Maybe (Inverse i s a err r) -> D.Session i s e a err r -> Index -> Image
        -> Maybe (TimerRef,Turn) -> Maybe D.Attempt -> Either Failure Machine
project spec proof ses ix old fired newJob = do
  added <- case newJob of
    Nothing -> Right []
    Just x -> case D.requestSpec (D.effectId x) run of
      Just (a,p,l,u) -> Right [Job (attempt x) (putAction spec a) p l u ReadyToLease]
      Nothing -> Left Corrupt
  let projected = old { workflowRev = rev, timers = updated ++ fresh
                 , ready = [(D.label k,putAction spec a) | (k,a) <- D.ready run]
                 , obligations = [Obligation (attempt x) p | (x,_) <- D.inFlight run,
                     Just (p@(S.Policy S.MustResolve _),_) <- [D.requestContract (D.effectId x) run]]
                 , status = case D.status run of
                     D.Waiting _ -> Waiting
                     D.Finished r -> Completed (putResult spec r)
                     D.Faulted _ f -> Faulted (frame "fault" (fault spec f))
                 , relay = added ++ filter survives (relay old)
                 , slot = case slot old of
                     Just item@(Slot _ k _ end _) | clockFloor old < end && k `elem` candidates -> Just item
                     _ -> Nothing }
  -- Preserve the list order of every historical observation. The index
  -- uses the complete, injective timer tie key (including birth revision).
  let observed = timerIndex (timers projected)
  unless (all (\(ref,t) -> Map.lookup (tie ref) observed == Just t) live) (Left Corrupt)
  pure (Machine spec proof ses ix (indexed ix projected))
  where
    run = D.snapshot ses
    rev = Rev (D.revision run)
    live = [(timer k,Scheduled t) | (t,k) <- D.timers run]
    timerIndex xs = Map.fromListWith (flip const) [(tie k,t) | (k,t) <- xs]
    known = timerIndex (timers old)
    current = timerIndex live
    fresh = [(k,t) | (k,t) <- live, Map.notMember (tie k) known]
    updated = map update (timers old)
    update pair@(k,Scheduled _) | Just (ref,turn) <- fired, ref == k = (k,Fired turn)
                                | Map.notMember (tie k) current = (k,Superseded rev)
                                | otherwise = pair
    update pair = pair
    candidates = case D.status run of
      D.Waiting _ -> map (D.label . fst) (D.ready run) ++ map (D.label . D.effectId . fst) (D.pendingDispatch run) ++
        [k | Job x@(Attempt k _) _ p _ _ _ <- relay old, S.repeatRule p == S.SameOperationKey,
             any (matchesExposure x) (D.inFlight run), any (matchesJob x . snd) (D.lifecycle run)]
      _ -> []
    matchesExposure x (y,_) = x == attempt y
    matchesJob x (D.PossibleExecution y _) = x == attempt y
    matchesJob _ _ = False
    survives (Job x _ _ _ _ _) = any (matches . snd) (D.lifecycle run)
      where matches (D.Claimed y) = x == attempt y
            matches (D.RetryPending y _) = x == attempt y
            matches (D.PossibleExecution y _) = x == attempt y
            matches _ = False

unexpired :: S.Time -> Maybe Slot -> Maybe Slot
unexpired t item@(Just (Slot _ _ _ end _)) | t < end = item
unexpired _ _ = Nothing

age :: S.Time -> Machine -> Machine
age t (Machine spec proof ses ix v) = Machine spec proof ses ix v { clockFloor = t, slot = unexpired t (slot v) }

earliestTimer :: [(TimerRef,TimerState)] -> [(TimerRef,TimerState)]
earliestTimer calendar = case earliest [(k,t) | (k,Scheduled t) <- calendar] of
  Nothing -> []
  Just (k,t) -> [(k,Scheduled t)]

next :: Image -> Next
next v = choose (clockFloor v) [(k,pos) | (Envelope _ k _ _,Pending pos) <- mailbox v]
                (timers v) (slot v)

effect :: D.Session i s e a err r -> S.Label -> D.EffectId
effect ses = D.EffectId owner
  where D.History _ owner _ _ _ _ = D.history ses

incoming :: Spec i s e a err r -> D.Session i s e a err r -> Envelope
         -> Either Failure (D.Command e)
incoming spec ses (Envelope _ _ target body) = case target of
  Cancel k | body == cancelBody -> Right (D.Cancel (effect ses k))
           | otherwise -> Left Corrupt
  _ -> do
    e <- eventOf spec body
    unless (putEvent spec e == body) (Left Corrupt)
    pure $ case target of
      Reply k -> D.Reply (effect ses k) e
      LiveSignal k -> D.Signal (effect ses k) e
      BufferedSignal k -> D.Signal (effect ses k) e

admit :: Envelope -> Machine -> Either Failure (Machine,Admission)
admit env@(Envelope _ key@(Message tenant _ _) target _) m@(Machine spec proof ses ix v)
  | tenant /= owner = Left Unauthorized
  -- Only a recovery cut can coexist with PossibleExecution on its
  -- selected key. Begin consumes every first-send cut. Let evidence
  -- retire that cut and join the FIFO even under admission pressure.
  | Just (Slot _ selected _ _ _) <- slot v, Reply k <- target,
    Just D.PossibleExecution{} <- lookup (effect ses selected) (D.lifecycle (D.snapshot ses)),
    any ((==k) . D.label . D.effectId . fst) (D.inFlight (D.snapshot ses)) =
      admit env (Machine spec proof ses ix v {slot=Nothing})
  | Just (Slot _ _ _ _ PauseFresh) <- slot v = Right (m,Deferred)
  | LiveSignal k <- target, effect ses k `notElem` D.listeners (D.snapshot ses) = Right (m,ListenerClosed)
  | otherwise = do
      _ <- incoming spec ses env
      let SeqNo n = lastPosition v
          pos = Position (clockFloor v) (SeqNo (n+1))
          Index rows keys i rev = ix
          index = Seq.length rows
          ix' = Index (rows Seq.|> (env,Pending pos)) (Map.insert key index keys) i rev
      unless (index < maxBound) (Left Exhausted)
      unless (Map.notMember key keys) (Left Corrupt)
      pure (Machine spec proof ses ix' (indexed ix' v { lastPosition = SeqNo (n+1) }),Inserted pos)
  where StartKey owner _ _ = baseKey (binding v)

install :: Eq e => Spec i s e a err r -> Maybe (Inverse i s a err r) -> D.Session i s e a err r -> Index -> Image
        -> Maybe Trigger -> D.Input e -> Either Failure (Machine,Resolution)
install spec proof ses (Index rows keys i rev) v key input = case D.advance ses input of
  Left err -> case key of
    Just Due {} -> Left Corrupt
    _ -> do
      refused <- Rejected <$> rejection spec err
      ix' <- record refused rev
      pure (Machine spec proof ses ix' (indexed ix' v),refused)
  Right (new,job) -> do
    turn <- witness spec new job
    let saved = Accepted turn
        mark = case key of Just (Due ref _) -> Just (ref,turn); _ -> Nothing
    ix' <- record saved (turn:rev)
    let reduced = D.storageSession new
    reduced `seq` pure ()
    updated <- project spec proof reduced ix' v mark job
    pure (updated,saved)
  where
    record result history = case key of
      Just (Mail k p) -> case Seq.lookup i rows of
        Just (env@(Envelope _ actual _ _),Pending pos) | actual == k && pos == p ->
          Right (Index (Seq.update i (env,Resolved pos result) rows) keys (i+1) history)
        _ -> Left Corrupt
      _ -> Right (Index rows keys i history)

candidate :: Machine -> Either Failure (Maybe (Plan,Machine,Resolution))
candidate m@(Machine spec proof ses ix v) = case next (front m) of
  Handle trigger -> do
    input <- case trigger of
      Mail k p@(Position t _) -> case lookupMessage k m of
        Just (env,Pending pos) | pos == p -> D.At t <$> incoming spec ses env
        _ -> Left Corrupt
      Due ref t -> case [k | (due,k) <- D.timers (D.snapshot ses), due == t, timer k == ref] of
        [k] -> Right (D.At t (D.Fire k))
        _ -> Left Corrupt
    (new,result) <- install spec proof ses ix v (Just trigger) input
    let Start _ fmt _ _ = binding v
        proposal = case result of
          Rejected f -> RejectInput f
          Accepted (Turn _ _ f _) -> Install f
    pure (Just (Plan (runId v) fmt (workflowRev v) trigger proposal,new,result))
  _ -> pure Nothing

publish :: Plan -> Machine -> Either Failure (Machine,Publication)
publish plan m
  | not (stillWins (clockFloor v) (front m) plan) = Right (m,Stale)
  | otherwise = do
      proposal <- candidate m
      case proposal of
        Just (expected,updated,result) | expected == plan -> Right (updated,Saved result)
        _ -> Left Corrupt
  where v = image m

local :: Rev -> Control -> Machine -> Either Failure (Machine,Publication)
local rev control m@(Machine spec proof ses ix v)
  | rev /= workflowRev v || not allowed = Right (m,Stale)
  | otherwise = case command of
      Nothing -> Right (m,Saved (Rejected (frame "stale-attempt" ())))
      Just cmd -> do
        (updated,r) <- install spec proof ses ix v Nothing (D.At (clockFloor v) cmd)
        pure (updated,Saved r)
  where
    allowed = case next (front m) of Idle -> True; Dispatch k -> control == Claim k; _ -> False
    command = case control of
      Claim k -> Just (D.Claim (effect ses k))
      Retry x -> D.Retry <$> find ((==x) . attempt) (map fst (D.inFlight (D.snapshot ses)))

-- Only a previously exposed, still repeatable job may receive a retry cut.
-- Ignore mail here. The committed cut and the later Begin arbitrate it.
retryLabels :: Machine -> [S.Label]
retryLabels (Machine _ _ ses _ v) =
  [k | j@(Job x@(Attempt k _) _ p _ _ _) <- relay v,
       S.repeatRule p == S.SameOperationKey,
       any ((==x) . attempt . fst) (D.inFlight (D.snapshot ses)),
       leaseDenial (v { mailbox = [], slot = Nothing }) j == Nothing]

reservable :: Maybe S.Label -> Machine -> Maybe S.Label
reservable after m@(Machine _ _ ses _ v)
  | status v /= Waiting || slot v /= Nothing = Nothing
  | otherwise = case filter (\k -> maybe True (< k) after) labels of
      [] -> least labels
      ks -> least ks
  where
    labels = retryLabels m ++ map fst (ready v) ++ [D.label (D.effectId x) | (x,_) <- D.pendingDispatch (D.snapshot ses)]
    least [] = Nothing
    least ks = Just (minimum ks)

reserve :: Bool -> OpId -> S.Label -> Intake -> Duration -> Machine -> (Machine,Either Denial Slot)
reserve allowRepeat op k policy (Duration size) m@(Machine spec proof ses ix v)
  | size == 0 || (policy == KeepOpen && size /= 1) = (m,Left InvalidDuration)
  | Just old@(Slot _ key _ _ p) <- slot v =
      (m,if k == key && p == policy then Right old else Left Busy)
  | status v /= Waiting || k `notElem` labels && not (allowRepeat && k `elem` retryLabels m) = (m,Left NoSuchWork)
  | otherwise = (Machine spec proof ses ix v { slot = Just cut },Right cut)
  where
    labels = map fst (ready v) ++ [D.label (D.effectId x) | (x,_) <- D.pendingDispatch (D.snapshot ses)]
    -- A recovery cut may not block evidence past its send deadline.
    end = minimum ((clockFloor v + size) :
       [t | k `notElem` labels, Job (Attempt l _) _ _ (S.Before t) _ _ <- relay v, k == l])
    cut = Slot op k (lastPosition v) end policy

jobOf :: Attempt -> Image -> Maybe Job
jobOf x v = find (\(Job a _ _ _ _ _) -> a == x) (relay v)

setRow :: Attempt -> Relay -> Image -> Image
setRow x row v = v { relay = map replace (relay v) }
  where
    replace job@(Job y body p l u _) | x == y = Job x body p l u row
                                     | otherwise = job

eligible :: Image -> Job -> Bool
eligible v (Job (Attempt k _) _ _ limit _ _) =
  status v == Waiting && (next v == Idle || next v == Dispatch k) &&
  (case limit of S.NoLimit -> True; S.Before t -> clockFloor v < t) &&
  null [() | (_,Scheduled t) <- timers v, t <= clockFloor v]

expiry :: Grant -> S.Time
expiry (Grant _ _ _ _ _ _ end) = end

-- Both selection and acquisition use the same live lease predicate.
leaseDenial :: Image -> Job -> Maybe Denial
leaseDenial v job@(Job _ _ policy _ _ row)
  | Recorded _ <- row = Just NoSuchWork
  | not (eligible v job) = Just Ineligible
  | Leased g <- row, t < expiry g = Just Busy
  | Sending g <- row, t < expiry g = Just Busy
  | Sending _ <- row, S.repeatRule policy == S.NoRepeat = Just NeedsReview
  | otherwise = Nothing
  where t = clockFloor v

acquire :: Authority -> Epoch -> Attempt -> Worker -> Duration -> Machine -> (Machine,Either Denial Grant)
acquire auth epoch x worker (Duration size) m@(Machine spec proof ses ix v)
  | size == 0 = (m,Left InvalidDuration)
  | otherwise = case jobOf x v of
      Nothing -> (m,Left NoSuchWork)
      Just job
        | Just reason <- leaseDenial (front m) job -> (m,Left reason)
        | otherwise -> (Machine spec proof ses ix (setRow x (Leased grant) v { lastFence = token }),Right grant)
  where
    t = clockFloor v
    Fence n = lastFence v
    token = Fence (n+1)
    grant = Grant auth (runId v) x worker epoch token (t+size)

begin :: Epoch -> Grant -> Machine -> Either Failure (Machine,Either Denial Exposure)
begin epoch g@(Grant _ rid x@(Attempt k n) _ era _ end) m@(Machine spec proof ses ix v)
  | epoch /= era = Right (m,Left WrongEpoch)
  | rid /= runId v || clockFloor v >= end = Right (m,Left Ineligible)
  | Just job@(Job _ body _ limit _ (Leased actual)) <- jobOf x v, actual == g, eligible (front m) job = do
      let started = (setRow x (Sending g) v) { slot = Nothing }
          eff = effect ses k
      case lookup eff (D.lifecycle (D.snapshot ses)) of
        Just (D.PossibleExecution old _) | attempt old == x ->
          Right (Machine spec proof ses ix started,Right (Exposure g (workflowRev v) body limit))
        _ -> do
          (updated,result) <- install spec proof ses ix started Nothing (D.At (clockFloor v) (D.BeginDispatch eff n))
          case result of
            Accepted (Turn rev _ _ _) -> pure (updated,Right (Exposure g rev body limit))
            _ -> Left Corrupt
  | otherwise = Right (m,Left Ineligible)

finish :: Grant -> Transport -> Machine -> (Machine,Finish)
finish g@(Grant _ _ x _ _ _ end) ack m@(Machine spec proof ses ix v)
  | Just (Job _ _ _ _ _ (Sending live)) <- jobOf x v, live == g, clockFloor v < end =
      if ack == Delivered then (Machine spec proof ses ix (setRow x (Recorded g) v),RecordedOutcome)
      else (m,Unconfirmed)
  | otherwise = (m,LostAuthority)

-- Protect the selected slot. A live lease is a reason to sleep, even
-- though the workflow ordering rule awards this opportunity to dispatch.
work :: Image -> Work
work = selectWork True

selectWork :: Bool -> Image -> Work
selectWork current v
  | Handle trigger <- winner = Process trigger
  | Faulted _ <- status v = InspectFault
  | Completed _ <- status v = RunComplete
  | k:_ <- [label | (label,_) <- ready v, winner == Idle || winner == Dispatch label] =
      ClaimEffect (workflowRev v) k
  | x:_ <- [a | j@(Job a _ _ _ _ _) <- relay v, leaseDenial v j == Nothing] = LeaseAttempt x
  | x:_ <- [a | Job a _ _ _ _ (Sending g) <- relay v, expiry g <= clockFloor v] = CheckReceiver x
  | x:_ <- [a | Obligation a _ <- obligations v, needsEvidence a] = CheckReceiver x
  | current, x:_ <- checks v = CheckReceiver x
  | otherwise = case (if current then wakes else legacyWakes) v of [] -> NoWork; ts -> WaitUntil (minimum ts)
  where
    winner = next v
    needsEvidence x = case jobOf x v of
      Just (Job _ _ _ _ _ (Recorded _)) -> True
      Nothing -> True
      _ -> False

-- Exposure survives a replacement lease. Check obligations even when mail,
-- a due timer or a different dispatch wins. A live lease is still protected.
checks :: Image -> [Attempt]
checks v = Map.elems (Map.fromList [(k,x) | x@(Attempt k _) <- due])
  where
    due = [x | Obligation x _ <- obligations v, available x] ++
          [x | Job x _ _ _ _ (Sending g) <- relay v, expiry g <= clockFloor v]
    live = Map.fromList [((k,n),expiry g) | Job (Attempt k n) _ _ _ _ row <- relay v,
                          g <- case row of Leased a -> [a]; Sending a -> [a]; _ -> []]
    available (Attempt k n) = maybe True (<= clockFloor v) (Map.lookup (k,n) live)

nextCheck :: Maybe S.Label -> Image -> Maybe Attempt
nextCheck after v = case filter (later after) xs ++ xs of
  x:_ -> Just x
  [] -> Nothing
  where
    xs = checks v
    later Nothing _ = True
    later (Just k) (Attempt l _) = k < l

hints :: Image -> [Reason]
hints v = nub (reasons (work v) v ++ [Reconcile | not (null (checks v))])

legacyHints :: Image -> [Reason]
legacyHints v = reasons (selectWork False v) v

reasons :: Work -> Image -> [Reason]
reasons selected v = case selected of
  Process (Mail _ _) -> [Inbox]
  Process (Due _ _) -> [Timer]
  InspectFault -> [Fault]
  CheckReceiver _ -> [Reconcile]
  ClaimEffect _ _ -> [dispatchReason Unclaimed]
  LeaseAttempt _ -> [dispatchReason RelayDue]
  _ -> []
  where
    dispatchReason fallback = case next v of Dispatch _ -> SlotDue; _ -> fallback

wakes :: Image -> [S.Time]
wakes v = legacyWakes v ++ [t | Job x _ _ (S.Before t) _ _ <- relay v, t > clockFloor v,
                                any (\(Obligation a _) -> a == x) (obligations v)]

legacyWakes :: Image -> [S.Time]
legacyWakes v = filter (> clockFloor v) $
  [t | (_,Scheduled t) <- timers v] ++ [end | Just (Slot _ _ _ end _) <- [slot v]]
    ++ [expiry g | Job _ _ _ _ _ row <- relay v, g <- case row of
                       Leased x -> [x]; Sending x -> [x]; _ -> []]
