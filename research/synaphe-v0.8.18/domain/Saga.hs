-- One purchase attempt per invoice. The calling application owns the mapping
-- between invoice, reservation and order. The bank never sees a budget.
module Saga
  ( Invoice(..), Saga, Phase(..), Input(..), Action(..), Fault(..)
  , begin, advance, expireUnsent, stage, invoice, observedReport, hold, cost, order, pendingAction
  ) where

import Saga.Internal
