-- Simulator for the original quote comparison. Only the simulator sees Case.
module Invoices
  ( Case(..), cases, Request(..), banks, priceA, priceB, Batch(..), runBatch
  , Decision(..), Start(..), chosen, amount, current, clientKey, orderKey
  ) where

import Control.Monad (foldM)
import Data.List (nub)
import FX
import Coordinator (choose, onTimeout)

-- Different customers can all use serial 7. A batch has one RFQ per customer.
data Request = Request ClientId Terms Case deriving (Eq, Show)
data Case = Both | AFirst | TimerFirst | NoB | Neither | Missed | Lost | InFlight
  deriving (Bounded, Enum, Eq, Show)
cases :: [Case]
cases = [minBound .. maxBound]

banks :: (BankId, BankId)
banks = (BankId "A", BankId "B")

priceA, priceB :: Side -> Price
priceA BuyEUR  = Price 11000 1200
priceA SellEUR = Price 10980 1200
priceB BuyEUR  = Price 11030 0
priceB SellEUR = Price 10950 0

-- Set up every conversation before any orders are delivered. The driver
-- alone holds both bank books. Neither bank can inspect the other.
data Start = Start Request Client (Maybe Quote) (Maybe Quote) deriving (Eq, Show)
data Decision = Decision
  { start :: Start
  , submitted :: Maybe Order
  , atCheck :: Client
  , bankAtCheck :: Maybe Report
  , finalClient :: Client
  } deriving (Eq, Show)

data Batch = Batch Bank Bank [Decision] deriving (Eq, Show)

clientKey :: Request -> RequestId
clientKey (Request who _ _) = RequestId who 7

orderKey :: Request -> OrderId
orderKey = OrderId . clientKey

current :: Decision -> Either Problem Phase
current d = let Start r _ _ _ = start d in phase (clientKey r) (finalClient d)

chosen :: Decision -> Maybe BankId
chosen d = case submitted d of
  Just (Order _ (Quote (QuoteId issuer _) _ _ _)) -> Just issuer
  Nothing -> Nothing

amount :: Decision -> Maybe Integer
amount d = case submitted d of
  Just (Order _ (Quote _ terms price _)) -> Just (totalCents terms price)
  Nothing -> Nothing

type Books = (Bank, Bank)

invite :: (Books,[Start]) -> Request -> Either Problem (Books,[Start])
invite ((a,b),pending) r@(Request who terms@(Terms side _) mode) = do
  let (ka,kb) = banks
  (c,mail) <- request (Tick 0) 7 terms (Tick 10) [ka,kb] (client who)
  let send enabled k p book
        | not enabled = Right (book,Nothing)
        | otherwise = do
            rfq <- maybe (Left WrongRecipient) Right (lookup k mail)
            (book',q) <- offer (Tick 1) (k,rfq) p (Tick 7) book
            Right (book',Just q)
  (a',qa) <- send (mode /= Neither) ka (priceA side) a
  (b',qb) <- send (mode `notElem` [Neither,NoB]) kb (priceB side) b
  Right ((a',b'),Start r c qa qb : pending)

-- The timer and A's reply can both occur at tick 5. Their order is an input.
-- A cutoff is earlier than the expiry (7) and the request deadline (10).
select :: Start -> Either Problem (Client, Maybe Order)
select (Start r@(Request _ _ mode) c qa qb) = do
  let deliver t mq x = maybe (Right x) (\q -> receive (Tick t) q x) mq
      key = clientKey r
  c1 <- deliver 2 qb c
  c2 <- case mode of
    TimerFirst -> Right c1
    AFirst -> deliver 5 qa c1
    _ -> deliver 3 qa c1
  (c3,placed) <- choose (Tick 5) key c2
  case mode of
    TimerFirst -> case deliver 5 qa c3 of
      Left WrongPhase -> Right (c3,placed)
      _ -> Left InconsistentReport
    _ -> Right (c3,placed)

-- At tick 8 the observer can inspect both records. A real client has only
-- its own state. If there is no confirmation, ask the bank at tick 9.
-- With no bank record, leave the original order pending.
settle :: (Books,[Decision]) -> Start -> Either Problem (Books,[Decision])
settle (books@(a,b),ds) s@(Start (Request _ _ mode) _ _ _) = do
  (pending,placed) <- select s
  case placed of
    Nothing -> Right (books, Decision s Nothing pending Nothing pending : ds)
    Just order@(Order oid (Quote (QuoteId issuer _) _ _ _)) -> do
      let withA = issuer == fst banks
          book = if withA then a else b
          arrival = if mode == Missed then Tick 7 else Tick 6
      (book',reply) <- if mode == InFlight then Right (book,Nothing) else do
        (updated,r) <- execute arrival order book
        Right (updated,Just r)
      seen <- case (mode,reply) of
        (Lost,_) -> Right pending
        (_,Nothing) -> Right pending
        (_,Just r) -> observe r pending
      let OrderId key = oid
      inquiry <- onTimeout key seen
      resolved <- case inquiry of
        Nothing -> Right seen
        Just ref -> maybe (Right seen) (\r -> observe r seen) (outcome ref book')
      let updatedBooks = if withA then (book',b) else (a,book')
      Right (updatedBooks,Decision s placed seen (outcome oid book') resolved : ds)

runBatch :: [Request] -> Either Problem Batch
runBatch rs
  | length (nub (map clientKey rs)) /= length rs = Left ReusedId
  | otherwise = do
      let (a,b) = banks
      (books,pending) <- foldM invite ((bank a,bank b),[]) rs
      ((a',b'),ds) <- foldM settle (books,[]) (reverse pending)
      Right (Batch a' b' (reverse ds))
