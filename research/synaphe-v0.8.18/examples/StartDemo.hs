-- Compare independent hosts with one shared registry. The external receiver
-- is identical in each pair. Count calls separately from business mutations.
module StartDemo where

import Data.IORef
import qualified Approval as A
import qualified Budget as B
import qualified FX as F
import qualified Publisher as Pub
import qualified Purchasing as P
import qualified Saga as S
import qualified Simulator as Ref
import Synaphe.Deterministic
import Synaphe.Runtime
import Synaphe.Runtime.Simulation (simulate)

type Host i s e a err r = Store (Session i s e a err r) a
type PurchaseHost = Host P.Purchase S.Saga S.Input S.Action S.Fault S.Phase
type ApprovalHost = Host A.Publication A.Stage A.Event A.Action A.Fault A.Result

right :: Show err => Either err a -> IO a
right = either (fail . show) pure

-- The business mutation happens inside the callback, after the lease check.
perform :: (Eq e, Show err) => Host i s e a err r -> (a -> IO e) -> IO ()
perform store execute = do
  let turn cmd = readView store >>= right . flip simulate cmd >>= commit
  [(key,_)] <- ready . inspect <$> readView store
  Saved (Receipt _ Continuing (Just x)) <- turn (Claim key)
  lease <- acquire store (Worker "Alice") x 3 >>= right
  result <- newIORef Nothing
  Recorded <- dispatch lease $ \delivery -> do
    event <- execute (payload delivery)
    writeIORef result (Just event)
    pure Accepted
  Just event <- readIORef result
  Saved (Receipt _ resultOfTurn Nothing) <- turn (Reply key event)
  case resultOfTurn of
    DefinitionFault fault -> fail (show fault)
    _ -> pure ()

-- The pair of orders in the fixture both select bank B.
data Purchases = Purchases { fills :: Int, costCents :: Integer, bookedCents :: Integer }
  deriving (Eq,Show)

twoOrders :: IO (P.Purchase,P.Purchase)
twoOrders = do
  (_,(p,_),(q,_)) <- right (Ref.prepare Ref.Printer)
  let forInvoice s = let order@(F.Order (F.OrderId key) _) = S.order s
                     in P.Purchase (S.invoice p) key order
  pure (forInvoice p,forInvoice q)

buy :: [PurchaseHost] -> IO Purchases
buy = buyWithBudget 200000

buyWithBudget :: Integer -> [PurchaseHost] -> IO Purchases
buyWithBudget limit stores = do
  ((bankA,bankB),(p,_),(q,_)) <- right (Ref.prepare Ref.Printer)
  budget <- right (B.open limit) >>= newIORef
  bank <- newIORef bankB
  let change (S.Change cmd) = do
        current <- readIORef budget
        (updated,receipt) <- right (B.apply (B.version current) cmd current)
        writeIORef budget updated
        pure (S.BudgetReply receipt)
      change _ = fail "expected a budget change"
      submit (S.Submit order) = do
        current <- readIORef bank
        (updated,report@(F.Filled _ _)) <- right (F.execute (F.Tick 6) order current)
        writeIORef bank updated
        pure (S.BankReply report)
      submit _ = fail "expected an order"
      trade store = do
        True <- tick store 6
        perform store submit
      book store = do
        perform store change
        Finished S.Purchased <- status . inspect <$> readView store
        pure ()
  mapM_ (flip perform change) stores
  mapM_ trade stores
  mapM_ book stores
  final <- readIORef bank
  let cost = sum [S.cost s | s <- [p,q], F.Order oid _ <- [S.order s],
                  Just _ <- [F.execution oid final]]
  Purchases (Ref.effects (bankA,final) [p,q]) cost . B.spent <$> readIORef budget

data Calls = Calls { models :: Int, prompts :: Int, tools :: Int, publications :: Int }
  deriving (Eq,Show)

approve :: [ApprovalHost] -> IO Calls
approve stores = do
  publisher <- newIORef Pub.empty
  actions <- newIORef []
  let execute action = do
        modifyIORef' actions (action:)
        case action of
          A.AskModel _ -> pure A.fakeModel
          A.Notify p _ -> pure (A.Notification p A.NoticeSent)
          A.RunTool p -> do
            ledger <- readIORef publisher
            (updated,proof) <- right (Pub.publish 0 p ledger)
            writeIORef publisher updated
            pure (A.Reported proof)
      run store = do
        perform store execute
        perform store execute
        [slot] <- listeners . inspect <$> readView store
        decision <- readView store >>= right . flip simulate (Signal slot (A.Approved A.Owner A.example))
        Saved (Receipt _ Continuing Nothing) <- commit decision
        perform store execute
        Finished A.Done <- status . inspect <$> readView store
        pure ()
  mapM_ run stores
  sent <- readIORef actions
  let count action = length (filter (==action) sent)
  Calls (count (A.AskModel A.draft)) (count (A.Notify A.example 5)) (length [() | A.RunTool _ <- sent])
    . Pub.writes <$> readIORef publisher

isolated :: IO (Purchases,Calls)
isolated = do
  (p,q) <- twoOrders
  first <- openIsolated P.purchase (RunId 41) 5 p >>= right
  second <- openIsolated P.purchase (RunId 42) 5 q >>= right
  a <- openIsolated A.workflow (RunId 43) 0 A.draft >>= right
  b <- openIsolated A.workflow (RunId 44) 0 A.draft >>= right
  (,) <$> buy [first,second] <*> approve [a,b]

-- Install these once per application and share the handles between callers.
shop :: IO (Registry P.Purchase S.Fault PurchaseHost)
shop = newRegistryWithOwnership "bookshop/purchases" P.purchaseKey P.orderKeys P.purchase

editor :: IO (Registry A.Publication A.Fault ApprovalHost)
editor = newRegistry "editor/publications" A.publicationKey A.workflow

registered :: IO (Purchases,Calls)
registered = do
  purchases <- shop
  (p,q) <- twoOrders
  Created rid original <- startOrLoad purchases 5 p >>= right
  Left (StartConflict other) <- startOrLoad purchases 5 q
  Loaded again same <- startOrLoad purchases 5 p >>= right
  if rid /= other || rid /= again then fail "lost purchase identity" else pure ()
  outcome <- buy [same]
  Finished S.Purchased <- status . inspect <$> readView original
  -- A retransmission after quote expiry must still find this exact run.
  Loaded _ finished <- startOrLoad purchases 20 p >>= right
  Finished S.Purchased <- status . inspect <$> readView finished
  approvals <- editor
  Created _ first <- startOrLoad approvals 0 A.draft >>= right
  Loaded _ second <- startOrLoad approvals 0 A.draft >>= right
  calls <- approve [second]
  Finished A.Done <- status . inspect <$> readView first
  Loaded _ closed <- startOrLoad approvals 100 A.draft >>= right
  Finished A.Done <- status . inspect <$> readView closed
  pure (outcome,calls)

-- Reverse the original collision: two invoices, one bank order. The
-- budget is large enough to expose double booking rather than declining.
orderInputs :: IO (P.Purchase,P.Purchase,P.Purchase)
orderInputs = do
  (_,(a,_),(b,_)) <- right (Ref.prepare Ref.Printer)
  let forInvoice inv s = let order@(F.Order (F.OrderId req) _) = S.order s
                         in P.Purchase (S.invoice inv) req order
  pure (forInvoice a a,forInvoice b a,forInvoice b b)

ownership :: IO (Purchases,Purchases,Purchases)
ownership = do
  (p,alias,q) <- orderInputs
  -- Deliberate negative control: the v0.4 invoice-only configuration.
  legacy <- newRegistry "negative-control" P.purchaseKey P.purchase
  Created _ one <- startOrLoad legacy 5 p >>= right
  Created _ two <- startOrLoad legacy 5 alias >>= right
  broken <- buyWithBudget 250000 [one,two]
  registry <- shop
  Created rid winner <- startOrLoad registry 5 p >>= right
  Left (OwnershipConflict owner) <- startOrLoad registry 5 alias
  if owner /= rid then fail "lost order owner" else pure ()
  protected <- buyWithBudget 250000 [winner]
  -- Use independent books for the two valid purchases.
  other <- shop
  Created _ a <- startOrLoad other 5 p >>= right
  Created _ b <- startOrLoad other 5 q >>= right
  independent <- buyWithBudget 250000 [a,b]
  pure (broken,protected,independent)

demo :: IO ()
demo = do
  putStrLn "Two orders for invoice 101 / two requests for the same publication"
  isolated >>= printCase "Independent stores"
  registered >>= printCase "Shared registry"
  (broken,protected,independent) <- ownership
  putStrLn "Two invoices / $2,500 available / bank cost and budget booked in cents"
  putStrLn ("One order, invoice-only control  " ++ show broken)
  putStrLn ("One order, ownership enforced    " ++ show protected)
  putStrLn ("Two independently owned orders   " ++ show independent)
  where
    printCase name (p,a) = putStrLn (name ++ "  " ++ show p ++ "  " ++ show a)
