module Main where

import Control.Monad (forM_, unless)
import qualified Budget as B
import qualified EffectOwner as Owner
import qualified Saga as S
import StoragePrograms (fx)
import Synaphe (Label(..))
import Synaphe.Storage (Authority(..), OperationKey(..), Run(..))
import Synaphe.Storage.Program (putAction)
import System.Environment (getArgs)

-- Exercise the ordinary enrollment path with fixed-size, distinct bindings.
-- Registration never calls the budget or submits a bank order.
main :: IO ()
main = do
  [mode,first,lastIndex] <- getArgs
  forM_ [read first .. read lastIndex :: Integer] $ \i -> do
    let key = OperationKey (Authority "growth") (Run (fromInteger i)) (Label "reserve")
        body = putAction fx (S.Change (B.Reserve (B.ReservationId (100000+i)) 100))
    Owner.register (key,body)
    _ <- if mode=="reserve" then Just <$> Owner.receive "reserve" "ok" (key,body) else pure Nothing
    pure ()
  ok <- Owner.current
  unless ok (fail "registration did not confirm")
