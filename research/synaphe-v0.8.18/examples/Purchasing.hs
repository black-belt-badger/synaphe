module Purchasing
  ( Purchase(..), purchaseKey, orderKeys, purchase, QuoteEvent(..), collect
  ) where

import qualified Budget as B
import Coordinator (choose)
import FX hiding (Expired)
import qualified Saga as S
import Synaphe

-- The only public purchase input is business data.
data Purchase = Purchase S.Invoice RequestId Order deriving (Eq, Show)

-- One registry per shop budget. A changed order still targets the same invoice.
purchaseKey :: Purchase -> Integer
purchaseKey (Purchase inv _ _) = S.invoiceNumber inv

-- Each order belongs to one purchase within this shop. Derive ownership
-- from the actual bank order, independently of the invoice key.
orderKeys :: Purchase -> [OrderId]
orderKeys (Purchase _ _ (Order oid _)) = [oid]

-- The adapter promises replay of budget commands by reservation identity.
-- A later inquiry can become irrelevant even if its request escaped.
budgetPolicy, orderPolicy, lookupPolicy :: Policy
budgetPolicy = Policy MustResolve SameOperationKey
orderPolicy = Policy MustResolve NoRepeat
lookupPolicy = Policy MayDetach SameOperationKey

bankContract :: S.Action -> Policy
bankContract (S.Change _) = budgetPolicy
bankContract (S.Submit _) = orderPolicy
bankContract (S.Enquire _) = lookupPolicy

purchase :: Workflow Purchase S.Saga S.Input S.Action S.Fault S.Phase
purchase = Workflow (Definition "bookshop.purchase" 5) initialisePurchase purchaseStep validReport bankContract
  where
    validReport (S.Submit order) (S.BankReply report) = checkReply order report == Right ()
    validReport _ _ = False

initialisePurchase :: Time -> Purchase -> Either S.Fault (Decision S.Saga S.Input S.Action S.Phase)
initialisePurchase t (Purchase inv key o@(Order _ (Quote _ _ (Price rate fee) (Tick expiry))))
  | expiry <= toInteger t || rate <= 0 || fee < 0 = Left S.InvalidInvoice
  | otherwise = do
      (s,reserve) <- S.begin inv key o
      pure (Await s [send (Label "reserve") budgetPolicy reserve])

submission, inquiry, escalation, review :: Label
submission = Label "order"
inquiry = Label "status"
escalation = Label "escalate"
review = Label "review"

releaseUnsent :: S.Saga -> Either S.Fault (Decision S.Saga S.Input S.Action S.Phase)
releaseUnsent s = do
  (next,release) <- S.expireUnsent s
  pure (Await next [send (Label "finish") budgetPolicy release])

purchaseStep :: Transition S.Saga S.Input S.Action S.Fault S.Phase
purchaseStep t s cause = case cause of
  Cancelled k (S.Submit _) | k == submission -> releaseUnsent s
  Expired k (S.Submit _) | k == submission -> releaseUnsent s
  TimedOut k (S.Submit (Order oid _)) | k == submission -> progress (S.Timeout oid) []
  Alarm k | k == escalation -> Right (Await s [Listen review])
  Answer _ (S.Change cmd) e@(S.BudgetReply (B.Receipt _ _ result))
    | accepts cmd result -> progress e []
  Answer k (S.Submit _) e@(S.BankReply _) | k == submission -> progress e cleanup
  Answer k (S.Enquire _) e@(S.NoRecord _) | k == inquiry -> progress e []
  Answer k (S.Enquire _) e@(S.BankReply _) | k == inquiry -> reconcile e
  -- The application host authenticates the source of verified bank evidence.
  Signalled k e@(S.BankReply _) | k == review -> reconcile e
  _ -> Left S.WrongMessage
  where
    cleanup = map Clean [Detach inquiry, Disarm escalation, StopListening review]
    reconcile e = progress e (Clean (Settle submission e) : cleanup)
    accepts (B.Reserve _ _) result = result == B.Held || result == B.Declined
    accepts (B.Book _) result = result == B.Booked
    accepts (B.Release _) result = result == B.Released
    progress event retire = do
      (next,action) <- S.advance s event
      case S.stage next of
        S.Purchased -> Right (Complete S.Purchased)
        S.Returned -> Right (Complete S.Returned)
        S.Blocked -> Right (Complete S.Blocked)
        _ -> case action of
          Just a@(S.Submit (Order _ (Quote _ _ _ (Tick expiry))))
            | toInteger t >= expiry -> releaseUnsent next
            | otherwise -> Right (Await next
                [Request submission orderPolicy a (Before (fromInteger expiry)) (Within 3)])
          Just a@(S.Enquire _) -> Right (Await next
            [send inquiry lookupPolicy a, After escalation 4])
          Just a@(S.Change _) -> Right (Await next (retire ++ [send (Label "finish") budgetPolicy a]))
          Nothing -> Right (Await next retire)

data QuoteEvent = Offered Quote deriving (Eq, Show)
type Invitation = (BankId,RFQ)

collect :: Workflow (ClientId,Integer,Terms,[BankId]) (RequestId,Client) QuoteEvent
                    Invitation Problem (Maybe Order)
collect = Workflow (Definition "bookshop.quotes" 5) begin step noSettlement (const (Policy MayDetach NoRepeat))
  where
    begin t (who,serial,terms,banks) = do
      let at = toInteger t
      (c,mail) <- request (Tick at) serial terms (Tick (at+10)) banks (client who)
      let invite msg@(bankId,_) = send (Label (show bankId)) (Policy MayDetach NoRepeat) msg
      pure (Await (RequestId who serial,c) (map invite mail ++ [After (Label "cutoff") 5]))
    step t (key,c) input = case input of
      Answer _ (issuer,_) (Offered q@(Quote (QuoteId bankId requestId) _ _ _))
        | issuer == bankId && key == requestId -> do
            updated <- receive at q c
            pure (Await (key,updated) [])
      Alarm (Label "cutoff") -> Complete . snd <$> choose at key c
      _ -> Left WrongRecipient
      where at = Tick (toInteger t)
