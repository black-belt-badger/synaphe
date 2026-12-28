-- | Trusted host protocol. Workflow definitions import only Synaphe.
module Synaphe.Runtime
  ( Store, View, Proposal, Lease, Delivery, Fence, Worker(..)
  , Commit(..), Receipt(..), Disposition(..), AcquireError(..), Ack(..), Outcome(..), RowState(..)
  , Registry, Start(..), StartError(..), newRegistry, newRegistryWithOwnership, startOrLoad
  , openIsolated, tick, observedAt, readView, inspect, journal, outbox, propose, commit, acquire, dispatch
  , MessageKey(..), Incoming(..), Position(..), Admission(..), Trigger(..), Resolution
  , admit, admitSignal, nextTurn, lookupReceipt, readMessage, readTimer
  , MessageState(..), TimerState(..), Progress(..), DriveResult(..), driveOne, driveUntil
  , Checkpoint(..), Write(..), Submit, driveOneWith, unanswered
  , Intake(..), Opportunity(..), requestDispatch, opportunity
  , deliveryKey, deliveryAttempt, deliveryFence, payload, fenceNumber
  ) where

import Synaphe.Deterministic (Disposition(..))
import Synaphe.Runtime.Internal hiding (simulate, simulateTimers)
