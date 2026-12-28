-- Deterministic message delivery for Alice and her colleague. Only this
-- module can see both bank books, the shared budget and the fault schedule.
module Simulator
  ( Delivery(..), First(..), Moment(..), Frame(..), Run(..), simulate, schedules
  , setups, prepare, effects
  ) where

import qualified Budget as B
import Coordinator (choose)
import FX
import Invoices (banks, priceA, priceB)
import qualified Saga as S

data Delivery = Confirmed | Expiry | MissingReply | DelayedOrder | Duplicate | LostAck
  deriving (Bounded, Enum, Eq, Show)
data First = Printer | Publisher deriving (Bounded, Enum, Eq, Show)
data Moment = Quotes | FirstCheck | SecondCheck | Sent | Answer | CheckStatus
            | NoAnswer | Recover | Finalise | Repeat | LateRejection
  deriving (Eq, Show)

-- A frame is a snapshot for the reader, never an input to a participant.
data Frame = Frame { moment :: Moment, budget :: B.Budget, lead :: S.Saga,
                     other :: S.Saga, trades :: Int } deriving (Eq, Show)
data Run = Run { frames :: [Frame], actions :: [S.Action] } deriving (Eq, Show)

setups :: [Integer]
setups = [100000,200000,220600,250000]

schedules :: [(Integer,First,Delivery)]
schedules = [(n,f,d) | n <- setups, f <- [minBound..maxBound], d <- [minBound..maxBound]]

liftResult :: Show e => Either e a -> Either String a
liftResult = either (Left . show) Right

ensure :: Bool -> String -> Either String ()
ensure True _ = Right ()
ensure False msg = Left msg

type Books = (Bank,Bank)
type Attempt = (S.Saga,S.Action)

-- Two independent conversations for the same shop, sharing the two banks.
-- Invoice numbers 101/102 deliberately differ from local RFQs 7/8.
prepare :: First -> Either String (Books,Attempt,Attempt)
prepare first = do
  let shop = ClientId "Bookshop"
      (ka,kb) = banks
      terms = Terms BuyEUR 1000
      open n = request (Tick 0) n terms (Tick 10) [ka,kb]
      quote mail (a,b) = do
        let get k = maybe (Left WrongRecipient) Right (lookup k mail)
        ra <- get ka
        rb <- get kb
        (a',qa) <- offer (Tick 1) (ka,ra) (priceA BuyEUR) (Tick 7) a
        (b',qb) <- offer (Tick 1) (kb,rb) (priceB BuyEUR) (Tick 7) b
        Right ((a',b'),qa,qb)
      plan n inv c = do
        let key = RequestId shop n
        (c',selected) <- liftResult (choose (Tick 5) key c)
        order <- maybe (Left "No eligible quote") Right selected
        attempt <- liftResult (S.begin (S.Invoice inv 1000) key order)
        Right (c',attempt)
  (c1,m1) <- liftResult (open 7 (client shop))
  (c2,m2) <- liftResult (open 8 c1)
  (books,qa,qb) <- liftResult (quote m1 (bank ka,bank kb))
  (both,qx,qy) <- liftResult (quote m2 books)
  c3 <- liftResult (receive (Tick 2) qb c2 >>= receive (Tick 2) qy
                  >>= receive (Tick 3) qa >>= receive (Tick 3) qx)
  (c4,p) <- plan 7 101 c3
  (_,q) <- plan 8 102 c4
  Right (case first of Printer -> (both,p,q)
                       Publisher -> (both,q,p))

oid :: S.Saga -> OrderId
oid s = case S.order s of Order k _ -> k

effects :: Books -> [S.Saga] -> Int
effects (a,b) ss = length [() | s <- ss, book <- [a,b], Just _ <- [execution (oid s) book]]

-- The budget owner serialises the two writes. Both applicants initially
-- use revision zero. A conflict retries the decision on current state.
change :: Integer -> B.Budget -> S.Action -> Either String (B.Budget,S.Input)
change v b (S.Change cmd) = do
  (b',reply) <- liftResult (case B.apply v cmd b of
    Left B.Stale -> B.apply (B.version b) cmd b
    r -> r)
  Right (b',S.BudgetReply reply)
change _ _ _ = Left "Expected a budget command"

deliver :: S.Saga -> S.Input -> Either String (S.Saga,Maybe S.Action)
deliver s = liftResult . S.advance s

dispatch :: Tick -> S.Action -> Books -> Either String (Books,Report)
dispatch t (S.Submit o@(Order _ (Quote (QuoteId issuer _) _ _ _))) (a,b)
  | issuer == fst banks = do
      (a',r) <- liftResult (execute t o a)
      Right ((a',b),r)
  | otherwise = do
      (b',r) <- liftResult (execute t o b)
      Right ((a,b'),r)
dispatch _ _ _ = Left "Expected a bank submission"

-- A status request returns only the named bank's observation.
lookupOrder :: Books -> S.Saga -> S.Action -> Either String S.Input
lookupOrder (a,b) s (S.Enquire k) | k == oid s =
  let Order _ (Quote (QuoteId issuer _) _ _ _) = S.order s
  in Right (maybe (S.NoRecord k) S.BankReply (outcome k (if issuer == fst banks then a else b)))
lookupOrder _ _ _ = Left "Expected a correlated status request"

required :: Maybe a -> Either String a
required = maybe (Left "Missing outgoing action") Right

-- Delivery faults affect the first applicant only. A second approved order
-- executes normally before we resolve the first. No outcome is inferred
-- from the schedule by the coordinator.
simulate :: Integer -> First -> Delivery -> Either String Run
simulate cap first mode = do
  (books,(p,askP),(q,askQ)) <- prepare first
  b0 <- liftResult (B.open cap)
  let frame at b x y bs = Frame at b x y (effects bs [x,y])
  (b1,replyP) <- change (B.version b0) b0 askP
  (p1,sendP) <- deliver p replyP
  (b2,replyQ) <- change (B.version b0) b1 askQ
  (q1,sendQ) <- deliver q replyQ
  let initial = [frame Quotes b0 p q books, frame FirstCheck b1 p1 q books,
                 frame SecondCheck b2 p1 q1 books]
      planned = [askP,askQ] ++ [cmd | Just cmd <- [sendP,sendQ]]
  case sendP of
    Nothing -> do
      ensure (sendQ == Nothing) "Same cost, different eligibility"
      Right (Run initial planned)
    Just submit -> do
      (bs,b3,q2,extras) <- case sendQ of
        Nothing -> Right (books,b2,q1,[])
        Just send -> do
          (updated,report) <- dispatch (Tick 6) send books
          (booking,cmd) <- deliver q1 (S.BankReply report)
          book <- required cmd
          (next,receipt) <- change (B.version b2) b2 book
          (complete,noMore) <- deliver booking receipt
          ensure (noMore == Nothing) "Unexpected second follow-up"
          Right (updated,next,complete,[book])
      let begin = initial ++ [frame Sent b2 p1 q1 books]
          trace = planned ++ extras
      (bs',immediate) <- case mode of
        DelayedOrder -> Right (bs,Nothing)
        _ -> do
          (done,r) <- dispatch (if mode == Expiry then Tick 7 else Tick 6) submit bs
          Right (done,if mode == MissingReply then Nothing else Just r)
      (before,prior,p2,reported,bankBooks) <- case immediate of
        Just r -> Right (begin,trace,p1,S.BankReply r,bs')
        Nothing -> do
          (checking,query) <- deliver p1 (S.Timeout (oid p1))
          lookupCmd <- required query
          answer <- lookupOrder bs' checking lookupCmd
          let waiting = begin ++ [frame CheckStatus b3 checking q2 bs']
              asked = trace ++ [lookupCmd]
          case answer of
            S.NoRecord _ -> do
              (unknown,none) <- deliver checking answer
              ensure (none == Nothing) "A missing record must not release funds"
              -- The original message finally arrives after the quote expired.
              (lateBooks,refusal) <- dispatch (Tick 11) submit bs'
              Right (waiting ++ [frame NoAnswer b3 unknown q2 bs'],asked,unknown,
                     S.BankReply refusal,lateBooks)
            _ -> Right (waiting,asked,checking,answer,bs')
      (updating,cmd) <- deliver p2 reported
      finish <- required cmd
      let mark = if mode == DelayedOrder then LateRejection else Answer
          answered = before ++ [frame mark b3 updating q2 bankBooks]
      (b4,receipt) <- change (B.version b3) b3 finish
      (steps,commands,b5,ack) <- if mode == LostAck then do
          retry <- required (S.pendingAction updating)
          (again,confirmation) <- change (B.version b3) b4 retry
          ensure (again == b4) "Duplicate bookkeeping changed the budget"
          Right (answered ++ [frame Recover b4 updating q2 bankBooks],
                 prior ++ [finish,retry],again,confirmation)
        else Right (answered,prior ++ [finish],b4,receipt)
      (done,none) <- deliver updating ack
      ensure (none == Nothing) "Unexpected follow-up after completion"
      let completed = steps ++ [frame Finalise b5 done q2 bankBooks]
      if mode == Duplicate then do
        (same,extra) <- deliver done reported
        ensure (same == done && extra == Nothing) "Duplicate confirmation changed the saga"
        Right (Run (completed ++ [frame Repeat b5 same q2 bankBooks]) commands)
      else Right (Run completed commands)
