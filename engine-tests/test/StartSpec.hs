module StartSpec (tests, race) where

import Control.Concurrent (forkFinally, newEmptyMVar, putMVar, readMVar, takeMVar)
import Control.Exception (throwIO)
import Control.Monad ((>=>), forM, forM_, replicateM_, unless)
import qualified Approval as A
import qualified Purchasing as P
import qualified FX as F
import qualified Simulator as Ref
import qualified Saga as S
import qualified StartDemo as D
import Synaphe
import Synaphe.Deterministic
import Synaphe.Runtime
import Synaphe.Runtime.Simulation (simulateTimers, simulate)

check :: String -> Bool -> IO ()
check message ok = unless ok (fail message)

-- Join all workers, propagating child failures. No sleeps or assumptions
-- about which caller gets to the registry first.
race :: [IO a] -> IO [a]
race actions = do
  readyGate <- newEmptyMVar
  startGate <- newEmptyMVar
  results <- forM actions $ \action -> do
    result <- newEmptyMVar
    _ <- forkFinally (putMVar readyGate () >> readMVar startGate >> action) (putMVar result)
    pure result
  replicateM_ (length actions) (takeMVar readyGate)
  putMVar startGate ()
  mapM (takeMVar >=> either throwIO pure) results

sameIntent :: IO ()
sameIntent = do
  editor <- D.editor
  starts <- race (replicate 32 (startOrLoad editor 0 A.draft))
  [(rid,created)] <- pure [(r,s) | Right (Created r s) <- starts]
  let loads = [(r,s) | Right (Loaded r s) <- starts]
  check "more than one authority" (length loads == 31 && all ((==rid) . fst) loads)
  -- A run ID alone would not demonstrate that the handles share a store.
  views@(firstView:_) <- mapM readView (created : map snd loads)
  [(key,A.AskModel request)] <- pure (ready (inspect firstView))
  check "key not bound to the winning run" (key == EffectId rid (Label "model") && request == A.draft)
  proposals <- mapM (D.right . flip simulate (Claim key)) views
  commits <- race (map commit proposals)
  [attempt] <- pure [x | Saved (Receipt _ Continuing (Just x)) <- commits]
  check "concurrent duplicate claims" (length (filter (==Reload) commits) == 31)
  Loaded rid' retry <- startOrLoad editor 99 A.draft >>= D.right
  v <- readView retry
  check "retry reset the claim or moved time" (rid' == rid && revision (inspect v) == 1 &&
    observedAt v == 0 && outbox v == [(attempt,Pending)])
  Left NotInFlight <- pure (simulate v (Reply key A.fakeModel))
  lease <- acquire retry (Worker "model") attempt 1 >>= D.right
  Recorded <- dispatch lease (const (pure Accepted))
  started <- readView retry
  let wrong = [A.Proposal 43 1 "publish" ["draft-7"], A.Proposal 42 2 "publish" ["draft-7"],
               A.Proposal 42 1 "delete" ["draft-7"], A.Proposal 42 1 "publish" ["other"]]
  forM_ wrong $ \p -> do
    Left (Rejected A.WrongProposal) <- pure (simulate started (Reply key (A.Proposed p)))
    pure ()
  -- An unrelated revision needs its own model call and human review.
  Created next distinct <- startOrLoad editor 4 (A.Publication 42 2 "draft-8") >>= D.right
  [(key2,A.AskModel _)] <- ready . inspect <$> readView distinct
  check "revision aliased original" (next /= rid && key /= key2)
  Left NotReady <- simulate <$> readView distinct <*> pure (Claim key)
  let updated = A.Proposal 42 2 "publish" ["draft-8"]
  D.perform distinct (const (pure (A.Proposed updated)))
  [(review,A.Notify proposal _)] <- ready . inspect <$> readView distinct
  check "new revision skipped review" (proposal == updated)
  candidate <- readView distinct >>= D.right . flip simulate (Claim review)
  Saved (Receipt _ Continuing (Just prompt)) <- commit candidate
  human <- acquire distinct (Worker "review") prompt 1 >>= D.right
  Recorded <- dispatch human (const (pure Accepted))
  [slot] <- listeners . inspect <$> readView distinct
  Left (Rejected A.WrongProposal) <- simulate <$> readView distinct <*>
    pure (Signal slot (A.Approved A.Owner A.example))
  denial <- readView distinct >>= D.right . flip simulate (Signal slot (A.Denied A.Owner updated))
  Saved (Receipt 6 (Completed A.Declined) Nothing) <- commit denial
  Loaded _ denied <- startOrLoad editor 9 (A.Publication 42 2 "draft-8") >>= D.right
  Finished A.Declined <- status . inspect <$> readView denied
  pure ()

differentOrders :: IO ()
differentOrders = do
  registry <- D.shop
  (p,q) <- D.twoOrders
  starts <- race [startOrLoad registry 5 x | x <- concat (replicate 16 [p,q])]
  [(rid,winner)] <- pure [(r,s) | Right (Created r s) <- starts]
  let conflicts = [r | Left (StartConflict r) <- starts]
      loads = [r | Right (Loaded r _) <- starts]
  check "order race" (conflicts == replicate 16 rid && loads == replicate 15 rid)
  D.Purchases 1 110300 110300 <- D.buy [winner]
  retries <- race [startOrLoad registry 100 p,startOrLoad registry 100 q]
  [(loadedId,closed)] <- pure [(r,s) | Right (Loaded r s) <- retries]
  [conflictId] <- pure [r | Left (StartConflict r) <- retries]
  v <- readView closed
  check "late request reopened an invoice" (loadedId == rid && conflictId == rid &&
    status (inspect v) == Finished S.Purchased && null (outbox v) && null (ready (inspect v)))

invalidThenValid :: IO ()
invalidThenValid = do
  registry <- D.shop
  (p@(P.Purchase inv req order),_) <- D.twoOrders
  let invalid = P.Purchase (S.Invoice (S.invoiceNumber inv) 0) req order
  Left (StartRejected (Rejected S.InvalidInvoice)) <- startOrLoad registry 5 invalid
  Created rid _ <- startOrLoad registry 5 p >>= D.right
  Left (StartConflict bound) <- startOrLoad registry 5 invalid
  check "rejected start poisoned binding" (bound == rid)
  editor <- D.editor
  Left (StartRejected (Rejected A.WrongProposal)) <- startOrLoad editor 0 (A.Publication 42 1 "")
  Created original store <- startOrLoad editor 0 A.draft >>= D.right
  D.Calls 1 1 1 1 <- D.approve [store]
  Left (StartConflict stillBound) <- startOrLoad editor 1 (A.Publication 42 1 "replacement")
  check "changed target or cross-namespace collision" (original == stillBound && original /= rid)

-- Different invoice numbers remain independent even when amounts coincide.
distinctInvoices :: IO ()
distinctInvoices = do
  registry <- D.shop
  (_,(p,_),(q,_)) <- D.right (Ref.prepare Ref.Printer)
  let input s = let order@(F.Order (F.OrderId req) _) = S.order s
                in P.Purchase (S.invoice s) req order
  Created one first <- startOrLoad registry 5 (input p) >>= D.right
  Created two second <- startOrLoad registry 5 (input q) >>= D.right
  check "distinct invoices merged" (one /= two)
  check "unrelated requests blocked" . (==1) . length . ready . inspect =<< readView first
  check "second request blocked" . (==1) . length . ready . inspect =<< readView second

-- A third workflow demonstrates that neither identity rule lives in Synaphe.
faulted :: IO ()
faulted = do
  let wf :: Workflow (Int,String) () () () String ()
      wf = Workflow (Definition "ordinary.timer" 1)
        (\_ _ -> Right (Await () [After (Label "alarm") 1]))
        (\_ _ _ -> Left "timer fault") noSettlement (const (Policy MayDetach SameOperationKey))
  directory <- newRegistry "clocks" fst wf
  Created rid s <- startOrLoad directory 0 (1,"same") >>= D.right
  True <- tick s 2
  Right [Receipt 1 (DefinitionFault (InternalRejection "timer fault")) Nothing] <- simulateTimers s
  Loaded same after <- startOrLoad directory 10 (1,"same") >>= D.right
  Faulted () (InternalRejection "timer fault") <- status . inspect <$> readView after
  Left (StartConflict conflict) <- startOrLoad directory 10 (1,"changed")
  Created other _ <- startOrLoad directory 10 (2,"same") >>= D.right
  check "faulted run replaced" (same == rid && conflict == rid && other /= rid)

-- The winning invoice can be either one. Only its exact retries may load.
sharedOrder :: IO ()
sharedOrder = do
  (p,alias,q) <- D.orderInputs
  registry <- D.shop
  starts <- race [startOrLoad registry 5 x | x <- concat (replicate 16 [p,alias])]
  [(rid,winner)] <- pure [(r,s) | Right (Created r s) <- starts]
  let conflicts = [r | Left (OwnershipConflict r) <- starts]
      loads = [r | Right (Loaded r _) <- starts]
  check "two invoice owners" (conflicts == replicate 16 rid && loads == replicate 15 rid)
  D.Purchases 1 110300 110300 <- D.buyWithBudget 250000 [winner]
  late <- race [startOrLoad registry 100 p,startOrLoad registry 100 alias]
  [owner] <- pure [r | Left (OwnershipConflict r) <- late]
  [(loaded,store)] <- pure [(r,s) | Right (Loaded r s) <- late]
  Finished S.Purchased <- status . inspect <$> readView store
  check "order released at completion" (owner == rid && loaded == rid)

  -- Losing a resource conflict cannot consume the second invoice.
  separate <- D.shop
  Created first _ <- startOrLoad separate 5 p >>= D.right
  Left (OwnershipConflict first') <- startOrLoad separate 5 alias
  Created second _ <- startOrLoad separate 5 q >>= D.right
  check "failed ownership attempt polluted admission" (first == first' && first /= second)

-- No part of a failed multi-resource acquisition may leak. Neither the
-- principal nor the shared resources are released on definition faults.
resourceSets :: IO ()
resourceSets = do
  let wf :: Workflow (Int,[Int]) () () () String ()
      wf = Workflow (Definition "ordinary.resources" 1)
        (\_ (k,_) -> if k < 0 then Left "invalid" else Right (Await () [After (Label "end") 1]))
        (\_ _ _ -> Left "fault") noSettlement (const (Policy MayDetach SameOperationKey))
  registry <- newRegistryWithOwnership "resources" fst snd wf
  Left (StartRejected (Rejected "invalid")) <- startOrLoad registry 0 (-1,[7])
  Created rid store <- startOrLoad registry 0 (1,[7,8]) >>= D.right
  Left (OwnershipConflict owner) <- startOrLoad registry 0 (2,[9,8])
  Created _ _ <- startOrLoad registry 0 (2,[9]) >>= D.right
  True <- tick store 2
  Right [Receipt 1 (DefinitionFault _) Nothing] <- simulateTimers store
  Left (OwnershipConflict still) <- startOrLoad registry 3 (3,[7])
  check "resource binding lost" (rid == owner && owner == still)

tests :: IO ()
tests = do
  (D.Purchases 2 220600 110300,D.Calls 2 2 2 1) <- D.isolated
  (D.Purchases 1 110300 110300,D.Calls 1 1 1 1) <- D.registered
  (D.Purchases 1 110300 220600,D.Purchases 1 110300 110300,D.Purchases 2 220600 220600) <- D.ownership
  sharedOrder
  resourceSets
  putStrLn "Ownership passed: one fill cannot fund two invoices, independent orders, 32-way race and atomic resource sets."
  sameIntent
  differentOrders
  invalidThenValid
  distinctInvoices
  faulted
  putStrLn "Identity passed: two controls, 32-way starts and claims, conflicts, validation and terminal retries."
