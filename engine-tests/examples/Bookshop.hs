-- | The application drives the real budget and bank operations. Only this
-- harness can see delivery faults. The workflow never receives a case name.
module Bookshop (Outcome(..), play, checkAgainstReference, beginPurchase) where

import qualified Budget as B
import qualified FX as F
import Harness
import Invoices (banks)
import qualified Purchasing as P
import qualified Saga as S
import qualified Simulator as Ref
import Synaphe (Time)
import Synaphe.Deterministic

type Purchase = Session P.Purchase S.Saga S.Input S.Action S.Fault S.Phase
type Books = (F.Bank,F.Bank)


data Outcome = Outcome
  { firstPhase :: S.Phase, secondPhase :: S.Phase, balance :: B.Budget
  , trades :: Int, requests :: [S.Action], splits :: Int
  } deriving (Eq, Show)

beginPurchase :: RunId -> S.Saga -> Either String Purchase
beginPurchase rid s =
  let o@(F.Order (F.OrderId key) _) = S.order s
  in checked (start P.purchase rid 5 (P.Purchase (S.invoice s) key o))

apply :: Integer -> B.Budget -> S.Action -> Either String (B.Budget,S.Input)
apply version b (S.Change cmd) = do
  (updated,receipt) <- checked $ case B.apply version cmd b of
    Left B.Stale -> B.apply (B.version b) cmd b
    result -> result
  pure (updated,S.BudgetReply receipt)
apply _ _ _ = Left "Expected bookkeeping"

reserve :: Integer -> B.Budget -> Purchase -> Either String (B.Budget,S.Action,Purchase)
reserve version b session = do
  (x,a,sent) <- dispatch 5 session
  (next,receipt) <- apply version b a
  result <- respond 5 x receipt sent
  pure (next,a,result)

-- Use the same retained receiver keys as the handwritten example.
execute :: Time -> Books -> S.Action -> Either String (Books,F.Report)
execute t (a,b) (S.Submit o@(F.Order _ (F.Quote (F.QuoteId issuer _) _ _ _))) = do
  let at = F.Tick (toInteger t)
  if issuer == fst banks then do
    (a',r) <- checked (F.execute at o a)
    pure ((a',b),r)
  else do
    (b',r) <- checked (F.execute at o b)
    pure ((a,b'),r)
execute _ _ _ = Left "Expected an exchange"

-- A dropped bookkeeping reply permits an explicit retry of this same effect.
book :: Bool -> B.Budget -> Purchase -> Either String (B.Budget,[S.Action],Purchase)
book lost b session = do
  let t = now (snapshot session)
      rev = B.version b
  (x,a,sent) <- dispatch t session
  (b',receipt) <- apply rev b a
  if lost then do
    (y,again,retried) <- retry t x sent
    require "Retry changed identity" (again == a && effectId x == effectId y && attemptNumber y == 2)
    require "Stale retry accepted" (rejected StaleAttempt (advance retried (At t (Retry x))))
    (b'',receipt') <- apply rev b' again
    require "Duplicate charge" (b'' == b' && receipt == receipt')
    done <- respond t y receipt' retried
    pure (b'',[a,again],done)
  else do
    done <- respond t x receipt sent
    pure (b',[a],done)

-- Only the first delivery is disturbed. The timer is read from the run.
settle :: Ref.Delivery -> Books -> B.Budget -> Purchase
       -> Either String (Books,B.Budget,[S.Action],Purchase)
settle mode books b session = do
  (x,order,sent) <- dispatch 5 session
  require "Missing order timeout" (map fst (timers (snapshot sent)) == [8])
  (after,answer,extra) <- case mode of
    Ref.DelayedOrder -> do
      (query,lookupAction,asked) <- inquire sent
      noRecord <- lookupBank books order lookupAction
      pending <- respond 9 query noRecord asked
      let run = snapshot pending
      require "An unknown exchange must remain unresolved" $
        null (ready run) && inFlight run == [(x,order)] && case status run of
          Waiting s -> S.stage s == S.Unknown && B.status (S.hold s) b == Just (S.cost s,B.Held)
          _ -> False
      (changed,report) <- execute 11 books order
      resolved <- respond 11 x (S.BankReply report) pending
      pure (changed,resolved,[lookupAction])
    Ref.MissingReply -> do
      (changed,_) <- execute 6 books order
      -- The external world changed while the checkpoint remained identical.
      (query,lookupAction,asked) <- inquire sent
      found <- lookupBank changed order lookupAction
      resolved <- respond 9 query found asked
      pure (changed,resolved,[lookupAction])
    _ -> do
      let at = if mode == Ref.Expiry then 7 else 6
      (changed,report) <- execute at books order
      let evidence = S.BankReply report
      resolved <- respond at x evidence sent
      if mode == Ref.Duplicate then
        require "Repeated reply emitted work"
          (rejected Duplicate (advance resolved (At at (Reply (effectId x) evidence))))
      else pure ()
      pure (changed,resolved,[])
  (final,more,done) <- book (mode == Ref.LostAck) b answer
  pure (after,final,extra ++ more,done)
  where
    inquire saved = do
      checking <- fireNext saved
      dispatch 8 checking

lookupBank :: Books -> S.Action -> S.Action -> Either String S.Input
lookupBank (a,b) (S.Submit (F.Order oid (F.Quote (F.QuoteId issuer _) _ _ _))) (S.Enquire k)
  | k == oid = pure (maybe (S.NoRecord k) S.BankReply (F.outcome k (if issuer == fst banks then a else b)))
lookupBank _ _ _ = Left "Inquiry must name the original order"

finish :: Purchase -> Either String S.Phase
finish s = case status (snapshot s) of
  Finished p -> Right p
  Waiting _ -> Left "Unfinished purchase"
  Faulted _ err -> Left (show err)

play :: Integer -> Ref.First -> Ref.Delivery -> Either String Outcome
play cap first mode = do
  (books,p,q) <- Ref.prepare first
  b0 <- checked (B.open cap)
  (b1,askP,p1) <- beginPurchase (RunId 1) (fst p) >>= reserve (B.version b0) b0
  (b2,askQ,q1) <- beginPurchase (RunId 2) (fst q) >>= reserve (B.version b0) b1
  let fulfil how bs b session = case status (snapshot session) of
        Finished S.Blocked -> pure (bs,b,[],session)
        _ -> settle how bs b session
  let planned = concatMap (map snd . ready . snapshot) [p1,q1]
  (bs,b3,qActions,q2) <- fulfil Ref.Confirmed books b2 q1
  (bs',b4,pActions,p2) <- fulfil mode bs b3 p1
  firstResult <- finish p2
  secondResult <- finish q2
  n <- checkReplay P.purchase p2
  m <- checkReplay P.purchase q2
  -- Requests are compared in decision order. The second order settles first.
  let ordered = [askP,askQ] ++ planned ++ qActions ++ pActions
  pure (Outcome firstResult secondResult b4 (Ref.effects bs' [fst p,fst q]) ordered (n+m))

checkAgainstReference :: (Integer,Ref.First,Ref.Delivery) -> Either String Int
checkAgainstReference key@(cap,first,mode) = do
  observed <- play cap first mode
  reference <- Ref.simulate cap first mode
  case reverse (Ref.frames reference) of
    [] -> Left "Missing reference"
    f:_ -> do
      require ("FX mismatch for " ++ show key) $
        firstPhase observed == S.stage (Ref.lead f) &&
        secondPhase observed == S.stage (Ref.other f) &&
        balance observed == Ref.budget f && trades observed == Ref.trades f &&
        requests observed == Ref.actions reference
      pure (splits observed)
