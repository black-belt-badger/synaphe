{-# LANGUAGE DeriveGeneric, DeriveAnyClass, StandaloneDeriving #-}
{-# OPTIONS_GHC -Wno-orphans #-}
-- The fixture owns the binary vocabulary. The library knows nothing about
-- bank orders, publishing rights, or the receiver's independent ledger.
module StoragePrograms
  ( ai, fx, programs, readTool, readAction, budgetData, loadBudget ) where

import Data.Binary (Binary)
import GHC.Generics (Generic)
import qualified Approval as A
import qualified Authorization.Internal as Auth
import qualified Budget.Internal as B
import qualified FX as F
import qualified Publisher.Internal as Pub
import qualified Purchasing as P
import qualified Saga as S
import Synaphe (Time)
import Synaphe.Storage
import Synaphe.Storage.Program

deriving instance Generic F.ClientId
instance Binary F.ClientId
deriving instance Generic F.BankId
instance Binary F.BankId
deriving instance Generic F.RequestId
instance Binary F.RequestId
deriving instance Generic F.QuoteId
instance Binary F.QuoteId
deriving instance Generic F.OrderId
instance Binary F.OrderId
deriving instance Generic F.Tick
instance Binary F.Tick
deriving instance Generic F.Side
instance Binary F.Side
deriving instance Generic F.Terms
instance Binary F.Terms
deriving instance Generic F.Price
instance Binary F.Price
deriving instance Generic F.Quote
instance Binary F.Quote
deriving instance Generic F.Order
instance Binary F.Order
deriving instance Generic F.Reason
instance Binary F.Reason
deriving instance Generic F.Report
instance Binary F.Report
deriving instance Generic B.ReservationId
instance Binary B.ReservationId
deriving instance Generic B.State
instance Binary B.State
deriving instance Generic B.Command
instance Binary B.Command
deriving instance Generic B.Receipt
instance Binary B.Receipt
deriving instance Generic S.Invoice
instance Binary S.Invoice
deriving instance Generic S.Phase
instance Binary S.Phase
deriving instance Generic S.Input
instance Binary S.Input
deriving instance Generic S.Action
instance Binary S.Action
deriving instance Generic S.Fault
instance Binary S.Fault
deriving instance Generic P.Purchase
instance Binary P.Purchase
deriving instance Generic A.Publication
instance Binary A.Publication
deriving instance Generic A.Proposal
instance Binary A.Proposal
deriving instance Generic A.Reviewer
instance Binary A.Reviewer
deriving instance Generic A.Fault
instance Binary A.Fault
deriving instance Generic A.Notice
instance Binary A.Notice
deriving instance Generic A.Result
instance Binary A.Result
deriving instance Generic Pub.Decision
instance Binary Pub.Decision

fx :: Spec P.Purchase S.Saga S.Input S.Action S.Fault S.Phase
fx = Spec P.purchase start (unframe "purchase") (unframe "fx-input") (frame "fx-input")
     state (frame "fx-action") (frame "fx-refusal") (frame "fx-result")
  where
    start p = Start (StartKey "shop" "purchase" (frame "invoice" (P.purchaseKey p)))
      (formatOf fx) (frame "purchase" p) [Resource "shop" "order" (frame "order" k) | k <- P.orderKeys p]
    state s = frame "saga" (S.invoice s,S.order s,S.stage s,S.observedReport s)

readAction :: Frame -> Either Failure S.Action
readAction = unframe "fx-action"

-- This file belongs to the mock budget service. Never put it in a Synaphe archive.
budgetData :: B.Budget -> Frame
budgetData (B.Budget limit version holds) = frame "budget-service" (limit,version,holds)

loadBudget :: Frame -> Either Failure B.Budget
loadBudget f = do
  (limit,version,holds) <- unframe "budget-service" f
  pure (B.Budget limit version holds)

data Event = Proposed A.Proposal | Approved A.Reviewer A.Proposal | Denied A.Reviewer A.Proposal
           | Notification A.Proposal A.Notice | Reported A.Proposal Pub.Decision
           | Investigated A.Reviewer A.Proposal (Maybe Pub.Decision)
           deriving (Generic,Binary)

encodeEvent :: A.Event -> Event
encodeEvent e = case e of
  A.Proposed p -> Proposed p
  A.Approved who p -> Approved who p
  A.Denied who p -> Denied who p
  A.Notification p n -> Notification p n
  A.Reported (Pub.Proof p d) -> Reported p d
  A.Investigated who (Pub.NoRecordYet p) -> Investigated who p Nothing
  A.Investigated who (Pub.Final (Pub.Proof p d)) -> Investigated who p (Just d)

decodeEvent :: Event -> A.Event
decodeEvent e = case e of
  Proposed p -> A.Proposed p
  Approved who p -> A.Approved who p
  Denied who p -> A.Denied who p
  Notification p n -> A.Notification p n
  Reported p d -> A.Reported (Pub.Proof p d)
  Investigated who p Nothing -> A.Investigated who (Pub.NoRecordYet p)
  Investigated who p (Just d) -> A.Investigated who (Pub.Final (Pub.Proof p d))

-- Encode only public observations of private values. Decoding persisted
-- authority belongs exclusively to this trusted host, never to the dashboard.
grantData :: A.Authorization -> (A.Proposal,Time,Time)
grantData grant = (A.authorizedProposal grant,A.issuedAt grant,A.validUntil grant)

readTool :: Frame -> Either Failure A.Authorization
readTool body = do
  (p,t,end) <- unframe "authorized-tool" body
  if t+5 == end then Right (Auth.Authorization p t end) else Left Corrupt

ai :: Spec A.Publication A.Stage A.Event A.Action A.Fault A.Result
ai = Spec A.workflow start (unframe "draft") (fmap decodeEvent . unframe "ai-input")
     (frame "ai-input" . encodeEvent) state action (frame "ai-refusal") (frame "ai-result")
  where
    start p = Start (StartKey "press" "publish" (frame "draft-key" (A.publicationKey p)))
                    (formatOf ai) (frame "draft" p) []
    state A.Thinking = frame "thinking" ()
    state (A.Reviewing p t n) = frame "review" (p,t,n)
    state (A.Authorized grant) = frame "authorized" (grantData grant)
    state (A.Investigating p n) = frame "investigate" (p,n)
    action (A.AskModel p) = frame "ask" p
    action (A.Notify p t) = frame "notify" (p,t)
    action (A.RunTool grant) = frame "authorized-tool" (grantData grant)

programs :: [Program]
programs = [Program ai,Program fx]
