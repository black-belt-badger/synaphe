-- One purchase attempt per invoice. The calling application owns the mapping
-- between invoice, reservation and order. The bank never sees a budget.
module Saga.Internal
  ( Invoice(..), Saga(..), Phase(..), Input(..), Action(..), Fault(..)
  , begin, advance, expireUnsent, stage, invoice, observedReport, hold, cost, order, pendingAction
  ) where

import qualified Budget as B
import FX (Order(..), OrderId(..), Quote(..), QuoteId(..), Report(..),
           Terms(..), Side(..), totalCents, RequestId, checkReply)

data Invoice = Invoice { invoiceNumber :: Integer, euros :: Integer }
  deriving (Eq, Show)

data Phase = Reserving | Blocked | Waiting | Checking | Unknown
           | Booking | Releasing | Purchased | Returned
  deriving (Eq, Show)
data Saga = Saga { savedInvoice :: Invoice, savedOrder :: Order, savedStage :: Phase
                 , evidence :: Maybe Report } deriving (Eq, Show)
data Input = BudgetReply B.Receipt | BankReply Report | Timeout OrderId
           | NoRecord OrderId deriving (Eq, Show)
data Action = Change B.Command | Submit Order | Enquire OrderId
  deriving (Eq, Show)
data Fault = InvalidInvoice | WrongMessage | Contradiction deriving (Eq, Show)

observedReport :: Saga -> Maybe Report
observedReport = evidence

invoice :: Saga -> Invoice
invoice = savedInvoice

order :: Saga -> Order
order = savedOrder

stage :: Saga -> Phase
stage = savedStage

-- This is a local withdrawal, not a bank rejection. Its caller must own
-- the queue and establish that no handoff took place.
expireUnsent :: Saga -> Either Fault (Saga,Action)
expireUnsent s
  | stage s == Waiting = Right (s { savedStage = Releasing },Change (B.Release (hold s)))
  | otherwise = Left Contradiction

hold :: Saga -> B.ReservationId
hold = B.ReservationId . invoiceNumber . invoice

orderId :: Saga -> OrderId
orderId s = case order s of Order oid _ -> oid

cost :: Saga -> Integer
cost s = case order s of Order _ (Quote _ terms price _) -> totalCents terms price

-- The quote must match this request. A reservation is an internal spending
-- allowance. It moves no money and must be granted before Submit is emitted.
begin :: Invoice -> RequestId -> Order -> Either Fault (Saga,Action)
begin inv key o@(Order oid (Quote (QuoteId _ qkey) (Terms side n) _ _))
  | invoiceNumber inv <= 0 || n <= 0 || n /= euros inv || side /= BuyEUR = Left InvalidInvoice
  | oid /= OrderId key || qkey /= key || cost s <= 0 = Left InvalidInvoice
  | otherwise = Right (s, Change (B.Reserve (hold s) (cost s)))
  where s = Saga inv o Reserving Nothing

-- Recover an unacknowledged local command by its original key. A dispatched
-- order may already have executed, so recovery asks for status instead.
pendingAction :: Saga -> Maybe Action
pendingAction s = case stage s of
  Reserving -> Just (Change (B.Reserve (hold s) (cost s)))
  Waiting -> Just (Enquire (orderId s))
  Checking -> Just (Enquire (orderId s))
  Unknown -> Just (Enquire (orderId s))
  Booking -> Just (Change (B.Book (hold s)))
  Releasing -> Just (Change (B.Release (hold s)))
  _ -> Nothing

advance :: Saga -> Input -> Either Fault (Saga,Maybe Action)
advance s msg = case msg of
  BudgetReply (B.Receipt k n result)
    | k /= hold s || n /= cost s -> Left WrongMessage
    | otherwise -> case (stage s,result) of
        (Reserving,B.Held) -> move Waiting (Just (Submit (order s)))
        (Reserving,B.Declined) -> move Blocked Nothing
        (Booking,B.Booked) -> move Purchased Nothing
        (Releasing,B.Released) -> move Returned Nothing
        (Purchased,B.Booked) -> unchanged
        (Returned,B.Released) -> unchanged
        (Blocked,B.Declined) -> unchanged
        (p,B.Held) | p /= Blocked -> unchanged
        _ -> Left Contradiction
  Timeout oid
    | oid /= orderId s -> Left WrongMessage
    | stage s `elem` [Waiting,Checking,Unknown] -> move Checking (Just (Enquire oid))
    | otherwise -> unchanged
  NoRecord oid
    | oid /= orderId s -> Left WrongMessage
    | stage s == Checking -> move Unknown Nothing
    | otherwise -> unchanged
  BankReply report
    | Left _ <- checkReply (order s) report -> Left WrongMessage
    | Just old <- evidence s -> if old == report then unchanged else Left Contradiction
    | stage s `notElem` [Waiting,Checking,Unknown] -> Left Contradiction
    | otherwise ->
        let next = case report of Filled _ _ -> Booking
                                  Rejected _ _ _ -> Releasing
            updated = s { savedStage = next, evidence = Just report }
        in Right (updated,pendingAction updated)
  where
    move p a = Right (s {savedStage = p},a)
    unchanged = Right (s,Nothing)
