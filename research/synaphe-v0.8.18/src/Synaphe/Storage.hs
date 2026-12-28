-- Trusted host port. DispatchInfo is constructed only on a fresh matched Begin.
module Synaphe.Storage
  ( module Synaphe.Storage.Types, Frame(Frame), DispatchResult(..), dispatchOnce
  , DispatchInfo, dispatchKey, dispatchGrant, dispatchAction, dispatchCutoff, dispatchRevision
  ) where

import Synaphe (SendBy)
import Synaphe.Storage.Types
import Synaphe.Storage.Frame

-- No Binary instance, public constructor or record-update path.
data DispatchInfo = DispatchInfo OperationKey Grant Rev Frame SendBy

dispatchKey :: DispatchInfo -> OperationKey
dispatchKey (DispatchInfo key _ _ _ _) = key
dispatchGrant :: DispatchInfo -> Grant
dispatchGrant (DispatchInfo _ g _ _ _) = g
dispatchAction :: DispatchInfo -> Frame
dispatchAction (DispatchInfo _ _ _ body _) = body
dispatchCutoff :: DispatchInfo -> SendBy
dispatchCutoff (DispatchInfo _ _ _ _ limit) = limit
dispatchRevision :: DispatchInfo -> Rev
dispatchRevision (DispatchInfo _ _ rev _ _) = rev

-- The trusted runtime alone sees submit. Resolving a lost Begin reads evidence
-- without ever yielding this branch again. Finish is a separate transaction.
data DispatchResult = Sent Transport (Write Finish)
                    | NoSend (Write (Either Denial Exposure))
dispatchOnce :: Monad m => Storage m -> Authority -> Epoch -> OpId -> OpId
             -> Grant -> (DispatchInfo -> m Transport) -> m DispatchResult
dispatchOnce store authority epoch beginId finishId grant send = do
  let request = Request authority epoch beginId (Begin grant)
  result <- submit store request
  case result of
    Applied (Right (Exposure actual@(Grant owner rid (Attempt label _) _ era _ _) rev body limit))
      | actual == grant, owner == authority, era == epoch -> do
          ack <- send (DispatchInfo (OperationKey owner rid label) actual rev body limit)
          Sent ack <$> submit store (Request authority epoch finishId (Finish grant ack))
    _ -> pure (NoSend result)
