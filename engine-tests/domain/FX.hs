-- Pure reference model. Every operation receives only one participant's state.
module FX
  ( ClientId(..), BankId(..), RequestId(..), QuoteId(..), OrderId(..)
  , Tick(..), Side(..), Terms(..), RFQ(..), Price(..), Quote(..)
  , Order(..), Execution(..), Report(..), exchangeCents, totalCents, execution
  , Reason(..), Problem(..), Phase(..)
  , Client, Bank, client, bank, phase, request, offer, receive, best, place
  , execute, outcome, observe, checkReply, close
  ) where

import Data.List (nub, sort)

-- One EUR/USD spot value date agreed for this scenario.
newtype ClientId = ClientId String deriving (Eq, Ord, Show)
newtype BankId = BankId String deriving (Eq, Ord, Show)
data RequestId = RequestId ClientId Integer deriving (Eq, Ord, Show)
data QuoteId = QuoteId BankId RequestId deriving (Eq, Ord, Show)
newtype OrderId = OrderId RequestId deriving (Eq, Ord, Show)
newtype Tick = Tick Integer deriving (Eq, Ord, Show)
data Side = BuyEUR | SellEUR deriving (Eq, Show)
data Terms = Terms Side Integer deriving (Eq, Show) -- whole EUR
data RFQ = RFQ RequestId Terms Tick deriving (Eq, Show) -- client decision deadline
data Price = Price { rateUnits :: Integer, feeCents :: Integer } deriving (Eq, Show)
data Quote = Quote QuoteId Terms Price Tick deriving (Eq, Show)

-- Rate units are 0.0001 USD per EUR. Round once, half up, to a USD cent.
exchangeCents :: Terms -> Price -> Integer
exchangeCents (Terms _ euros) price = (euros * rateUnits price + 50) `div` 100

totalCents :: Terms -> Price -> Integer
totalCents terms@(Terms side _) price =
  let gross = exchangeCents terms price
  in case side of
       BuyEUR -> gross + feeCents price
       SellEUR -> gross - feeCents price

valid :: Terms -> Price -> Bool
valid terms price =
  rateUnits price > 0 && feeCents price >= 0 && totalCents terms price > 0

data Order = Order OrderId Quote deriving (Eq, Show)
data Reason = Expired deriving (Eq, Show)
-- A fill is a bank fact. A report can be sent repeatedly or never arrive.
data Execution = Execution Order Tick deriving (Eq, Show)
data Decision = Traded Execution | Refused Order Reason Tick deriving (Eq, Show)
data Report = Filled Order Tick | Rejected Order Reason Tick deriving (Eq, Show)

data Problem = InvalidRequest | ReusedId | WrongRecipient | WrongTerms
             | InvalidQuote | Late | WrongPhase | UnknownQuote | InconsistentReport
  deriving (Eq, Show)
data Phase = Collecting | Awaiting Order | Final Report | NoTrade deriving (Eq, Show)

-- A client owns one conversation per RFQ. A bank remembers its own offers
-- and decisions across many clients. No constructor exposes mutable books.
data Client = Client ClientId [(RequestId, Conversation)] deriving (Eq, Show)
data Conversation = Conversation RFQ [BankId] [Quote] Phase deriving (Eq, Show)
data Bank = Bank BankId [(QuoteId, (RFQ, Quote))] [(OrderId, Decision)] deriving (Eq, Show)

client :: ClientId -> Client
client who = Client who []

bank :: BankId -> Bank
bank who = Bank who [] []

get :: RequestId -> Client -> Either Problem Conversation
get key@(RequestId owner _) (Client who records)
  | owner /= who = Left WrongRecipient
  | otherwise = maybe (Left InvalidRequest) Right (lookup key records)

put :: Conversation -> Client -> Client
put rec@(Conversation (RFQ key _ _) _ _ _) (Client who records) =
  Client who ((key, rec) : filter ((/= key) . fst) records)

phase :: RequestId -> Client -> Either Problem Phase
phase key c = do
  Conversation _ _ _ p <- get key c
  pure p

request :: Tick -> Integer -> Terms -> Tick -> [BankId] -> Client
        -> Either Problem (Client, [(BankId, RFQ)])
request now serial terms@(Terms _ amount) deadline invited c@(Client who records)
  | amount <= 0 || deadline <= now || null invited = Left InvalidRequest
  | length (nub invited) /= length invited = Left InvalidRequest
  | key `elem` map fst records = Left ReusedId
  | otherwise = Right (put (Conversation rfq invited [] Collecting) c,
                       [(b,rfq) | b <- invited])
  where
    key = RequestId who serial
    rfq = RFQ key terms deadline

-- The caller delivers the addressed RFQ. Pricing is an explicit bank input.
offer :: Tick -> (BankId, RFQ) -> Price -> Tick -> Bank
      -> Either Problem (Bank, Quote)
offer now (to, rfq@(RFQ key terms@(Terms _ amount) deadline)) price expiry
      b@(Bank who offers decisions)
  | to /= who = Left WrongRecipient
  | amount <= 0 || not (valid terms price) = Left InvalidQuote
  | Just (original,old) <- lookup qid offers =
      if original == rfq && old == quote then Right (b,old) else Left ReusedId
  | now >= deadline || now >= expiry = Left Late
  | otherwise = Right (Bank who ((qid,(rfq,quote)):offers) decisions,quote)
  where
    qid = QuoteId who key
    quote = Quote qid terms price expiry

receive :: Tick -> Quote -> Client -> Either Problem Client
receive now q@(Quote qid@(QuoteId who key) terms price expiry) c = do
  Conversation rfq@(RFQ _ wanted deadline) invited quotes p <- get key c
  let matching = [old | old@(Quote k _ _ _) <- quotes, k == qid]
  if who `notElem` invited then Left WrongRecipient
  else if terms /= wanted then Left WrongTerms
  else if not (valid terms price) then Left InvalidQuote
  else if q `elem` matching then Right c
  else if not (null matching) then Left ReusedId
  else if p /= Collecting then Left WrongPhase
  else if now >= min deadline expiry then Left Late
  else Right (put (Conversation rfq invited (q:quotes) p) c)

-- An optional selection policy. The client can instead name any live quote.
best :: Tick -> RequestId -> Client -> Either Problem (Maybe QuoteId)
best now key c = do
  Conversation (RFQ _ terms@(Terms side _) deadline) _ quotes p <- get key c
  let score price = case side of
        BuyEUR -> totalCents terms price
        SellEUR -> negate (totalCents terms price)
      ranked = sort [(score price,qid) | Quote qid _ price expiry <- quotes,
                          now < min deadline expiry]
  case (p, ranked) of
    (Collecting, (_,qid):_) -> Right (Just qid)
    (Collecting, []) -> Right Nothing
    _ -> Left WrongPhase

place :: Tick -> QuoteId -> Client -> Either Problem (Client, Order)
place now qid@(QuoteId _ key) c = do
  Conversation rfq@(RFQ _ _ deadline) invited quotes p <- get key c
  case (p, [q | q@(Quote k _ _ _) <- quotes, k == qid]) of
    (Collecting, [q@(Quote _ _ _ expiry)])
      | now < min deadline expiry ->
          let order = Order (OrderId key) q
          in Right (put (Conversation rfq invited quotes (Awaiting order)) c,order)
      | otherwise -> Left Late
    (Collecting, _) -> Left UnknownQuote
    _ -> Left WrongPhase

close :: RequestId -> Client -> Either Problem Client
close key c = do
  Conversation rfq invited qs p <- get key c
  if p == Collecting then Right (put (Conversation rfq invited qs NoTrade) c)
  else Left WrongPhase

reported :: Report -> Order
reported (Filled order _) = order
reported (Rejected order _ _) = order

outcome :: OrderId -> Bank -> Maybe Report
outcome oid (Bank _ _ decisions) = report <$> lookup oid decisions

execution :: OrderId -> Bank -> Maybe Execution
execution oid (Bank _ _ decisions) = case lookup oid decisions of
  Just (Traded trade) -> Just trade
  _ -> Nothing

report :: Decision -> Report
report (Traded (Execution order at)) = Filled order at
report (Refused order reason at) = Rejected order reason at

-- Look for an existing result before applying expiry to a new submission.
execute :: Tick -> Order -> Bank -> Either Problem (Bank, Report)
execute now order@(Order oid q@(Quote qid@(QuoteId issuer key) _ _ expiry))
        b@(Bank who offers decisions)
  | who /= issuer || oid /= OrderId key = Left WrongRecipient
  | Just r <- outcome oid b =
      if reported r == order then Right (b,r) else Left ReusedId
  | fmap snd (lookup qid offers) /= Just q = Left UnknownQuote
  | otherwise =
      let decision = if now < expiry then Traded (Execution order now)
                     else Refused order Expired now
      in Right (Bank who offers ((oid,decision):decisions),report decision)

checkReply :: Order -> Report -> Either Problem ()
checkReply expected r =
  let Order _ (Quote _ _ _ expiry) = expected
      consistent = case r of
        Filled _ at -> at < expiry
        Rejected _ Expired at -> at >= expiry
  in if reported r == expected && consistent then Right () else Left InconsistentReport

observe :: Report -> Client -> Either Problem Client
observe r c = do
  let Order (OrderId key) _ = reported r
  Conversation rfq invited qs p <- get key c
  case p of
    Awaiting expected -> do
      checkReply expected r
      Right (put (Conversation rfq invited qs (Final r)) c)
    Final old | old == r -> Right c
    _ -> Left InconsistentReport
