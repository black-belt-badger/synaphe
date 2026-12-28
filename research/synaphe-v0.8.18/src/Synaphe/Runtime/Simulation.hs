-- | Compatibility with the v0.4.2 single-input experiments. These helpers
-- do not assign a message identity. Only use them for the old simulations.
module Synaphe.Runtime.Simulation (simulate, simulateTimers, simulateAcquire) where

import Synaphe.Runtime.Internal (simulate, simulateTimers, simulateAcquire)
