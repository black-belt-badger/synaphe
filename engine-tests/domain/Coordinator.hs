-- Pure purchasing decisions. No bank book, simulator schedule or budget object.
module Coordinator (choose, onTimeout) where

import FX

-- Make an order value locally. Dispatch is a separate effect.
choose :: Tick -> RequestId -> Client -> Either Problem (Client,Maybe Order)
choose now key c = do
  winner <- best now key c
  case winner of
    Nothing -> do
      closed <- close key c
      Right (closed,Nothing)
    Just qid -> do
      (pending,order) <- place now qid c
      Right (pending,Just order)

onTimeout :: RequestId -> Client -> Either Problem (Maybe OrderId)
onTimeout key c = do
  p <- phase key c
  pure $ case p of
    Awaiting (Order oid _) -> Just oid
    _ -> Nothing
