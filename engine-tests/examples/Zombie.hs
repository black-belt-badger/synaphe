-- Deterministic interleavings. No sleeps, threads, external calls or database.
module Zombie (Protection(..), Arrival(..), replay, demo) where

import Control.Monad (forM_, unless)
import Data.IORef
import Synaphe
import Synaphe.Deterministic
import Synaphe.Runtime

data Protection = Plain | FenceOnly | KeyOnly | Both deriving (Eq, Show, Enum, Bounded)
data Arrival = NewFirst | OldFirst deriving (Eq, Show, Enum, Bounded)

-- One resource and one immutable intent, as in Leases.qnt.
data Receiver = Receiver (Maybe Fence) [EffectId] Int

receive :: Protection -> IORef Receiver -> Delivery String -> IO Ack
receive p cell msg = atomicModifyIORef' cell $ \r@(Receiver high keys writes) ->
  let key = deliveryKey msg
      token = Just (deliveryFence msg)
      fenced = p == FenceOnly || p == Both
      keyed = p == KeyOnly || p == Both
      duplicate = keyed && key `elem` keys
      saved = if keyed && not duplicate then key:keys else keys
      count = if duplicate then writes else writes + 1
  in if fenced && token < high
       then (r, ReceiverRefused)
       else (Receiver (max token high) saved count, Accepted)

-- Plain and FenceOnly deliberately violate the declared same-key repeat contract.
publication :: Workflow () () Bool String String ()
publication = Workflow (Definition "zombie" 1)
  (\_ () -> Right (Await () [send (Label "publish") (Policy MustResolve SameOperationKey) "draft-7-v1"]))
  (\_ _ _ -> Right (Complete ())) noSettlement (const (Policy MustResolve SameOperationKey))

replay :: Protection -> Arrival -> IO (Outcome, Int)
replay policy order = do
  let rid = RunId 7
  Right store <- openIsolated publication rid 0 ()
  view <- readView store
  Right proposal <- pure (propose view (Claim (EffectId rid (Label "publish"))))
  Saved (Receipt _ Continuing (Just x)) <- commit proposal
  Right first <- acquire store (Worker "Alice") x 1
  cell <- newIORef (Receiver Nothing [] 0)
  let apply = receive policy cell
  result <- dispatch first $ \a -> do
    -- Pause after the last local check. Both callbacks below run outside the store.
    True <- tick store 1
    Right second <- acquire store (Worker "Bob") x 1
    let takeOver f = do
          Recorded <- dispatch second $ \b -> do
            unless (deliveryKey a == deliveryKey b && deliveryAttempt a == deliveryAttempt b
                    && payload a == payload b && deliveryFence a < deliveryFence b)
              (fail "identity changed or fence did not increase")
            f b
          pure ()
    case order of
      NewFirst -> takeOver apply >> apply a
      OldFirst -> do
        ack <- apply a
        takeOver apply
        pure ack
  [(_,Delivered)] <- outbox <$> readView store
  Receiver _ _ writes <- readIORef cell
  pure (result,writes)

demo :: IO ()
demo = do
  putStrLn "Lease takeover / arrival order / receiver policy / stale completion / writes"
  forM_ [NewFirst,OldFirst] $ \order ->
    forM_ [Plain,FenceOnly,KeyOnly,Both] $ \policy -> do
      (result,writes) <- replay policy order
      putStrLn (show order ++ "  " ++ show policy ++ "  " ++ show result ++ "  " ++ show writes)
