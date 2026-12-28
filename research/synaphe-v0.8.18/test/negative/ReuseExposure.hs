module ReuseExposure where
import Synaphe.Storage
-- An observation must not typecheck as a fresh callback.
wrong :: Exposure -> Frame
wrong = dispatchAction
