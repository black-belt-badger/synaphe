module RecoverySpec (spec, schedules, Event(..), Worker(..), Receiver(..)) where

import Data.List (delete, intercalate, sort)
import Data.Traversable (mapAccumM)
import Test.Hspec (Spec, describe, it, shouldBe)

-- Independent replay of the finite schedules exported from Outbox.qnt.
-- Each fixture includes the initial state and one row per attempted resume
-- or successful transition, including deliveries after the sender is done.
data Worker = Alice | Bob deriving (Eq, Ord, Show)
data Stage = Idle | Held | Waiting | Reply | Down deriving (Eq, Show)
data Decision = Open | Approved | Denied deriving (Eq, Show)
data Row = Absent | Pending | Done deriving (Eq, Show)
data Receiver = Plain | Keyed deriving (Eq)
data Event
  = Approve | Deny | Commit | Claim Worker | Send Worker
  | Deliver Worker | Crash Worker | Finish Worker
  deriving (Show)

data State = State
  { decision :: Decision
  , row :: Row
  , alice :: Stage
  , bob :: Stage
  , wire :: [Worker]
  , sends :: Int
  , writes :: Int
  , receipt :: Bool
  }

initial :: State
initial = State Open Absent Idle Idle [] 0 0 False

stage :: Worker -> State -> Stage
stage Alice = alice
stage Bob = bob

setStage :: Worker -> Stage -> State -> State
setStage Alice next state = state {alice = next}
setStage Bob next state = state {bob = next}

live :: Stage -> Bool
live current = current `elem` [Held, Waiting, Reply]

apply :: Receiver -> State -> Event -> Either String State
apply receiver state event = case event of
  Approve -> resume Approved
  Deny -> resume Denied
  Commit
    | decision state == Approved && row state == Absent ->
        Right state {row = Pending}
  Claim worker
    | row state == Pending
    , stage worker state == Idle
    , worker `notElem` wire state
    , not (live (alice state) || live (bob state)) ->
        Right (setStage worker Held state)
  Send worker
    | stage worker state == Held && decision state == Approved ->
        Right (setStage worker Waiting state)
          {wire = worker : wire state, sends = sends state + 1}
  Crash worker
    | live (stage worker state) -> Right (setStage worker Down state)
  Deliver worker
    | worker `elem` wire state ->
        let listening = stage worker state == Waiting
            delivered = if listening then setStage worker Reply state else state
            duplicate = receiver == Keyed && receipt state
        in Right delivered
          { wire = delete worker (wire state)
          , writes = if duplicate then writes state else writes state + 1
          , receipt = receiver == Keyed
          }
  Finish worker
    | stage worker state == Reply ->
        Right (setStage worker Idle state) {row = Done}
  _ -> Left ("Disabled event " ++ show event)
  where
    resume answer = Right (if decision state == Open then state {decision = answer} else state)

render :: State -> String
render state = intercalate "\t"
  [ show (decision state), show (row state), show (alice state), show (bob state)
  , case sort (wire state) of
      [] -> "-"
      workers -> intercalate "," (map show workers)
  , show (sends state), show (writes state)
  , if receipt state then "run-7/publish/draft-7/rev-1" else "-"
  ]

replay :: String -> Receiver -> [Event] -> Int -> Spec
replay name receiver events expectedWrites = it name $ do
  fixture <- readFile ("verification/quint/fixtures/" ++ name ++ ".tsv")
  let header = "decision\trow\tAlice\tBob\twire\tsends\twrites\treceipt"
      advance state event = do
        next <- apply receiver state event
        pure (next, render next)
      observed = do
        (final, rows) <- mapAccumM advance initial events
        pure (writes final, header : render initial : rows)
  observed `shouldBe` Right (expectedWrites, lines fixture)

schedules :: [(String, Receiver, [Event], Int)]
schedules =
  let start = [Approve, Commit, Claim Alice]
      takeover = [Claim Bob, Send Bob, Deliver Bob, Finish Bob]
      lostReply = start ++ [Send Alice, Deliver Alice, Crash Alice] ++ takeover
      late = start ++ [Send Alice, Crash Alice] ++ takeover ++ [Deliver Alice]
  in [ ("Denied", Keyed, [Deny, Approve], 0)
     , ("Retry", Keyed, [Approve, Approve, Commit, Claim Alice, Send Alice, Approve, Deny,
                         Deliver Alice, Finish Alice, Approve], 1)
     , ("BeforeSend", Plain, start ++ [Crash Alice] ++ takeover, 1)
     , ("Plain", Plain, lostReply, 2)
     , ("Keyed", Keyed, lostReply, 1)
     , ("LatePlain", Plain, late, 2)
     , ("LateKeyed", Keyed, late, 1)
     ]

spec :: Spec
spec = describe "Quint approval and recovery traces" $
  mapM_ (\(name, receiver, events, writesExpected) -> replay name receiver events writesExpected) schedules
