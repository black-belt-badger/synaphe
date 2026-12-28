{-# LANGUAGE DeriveGeneric, StandaloneDeriving #-}
{-# OPTIONS_GHC -Wno-orphans #-}
-- The lab format is pinned to this schema. Keep binary dependencies out of
-- the author and interpreter modules. Only public value constructors here.
module Synaphe.Storage.Wire () where
import Data.Binary (Binary)
import GHC.Generics (Generic)
import Synaphe
import Synaphe.Deterministic.Internal (Violation(..), Fault(..), Disposition(..), RunId(..), EffectId(..), Attempt(..), TimerKind(..), Phase(..), Status(..))
deriving instance Generic Label
instance Binary Label
deriving instance Generic Definition
instance Binary Definition
deriving instance Generic EndRule
instance Binary EndRule
deriving instance Generic Repeat
instance Binary Repeat
deriving instance Generic Policy
instance Binary Policy
deriving instance Generic ReplyTimeout
instance Binary ReplyTimeout
deriving instance Generic SendBy
instance Binary SendBy
deriving instance Generic Violation
instance Binary Violation
deriving instance Generic (Cleanup e)
instance (Binary e) => Binary (Cleanup e)
deriving instance Generic (Effect a e)
instance (Binary a, Binary e) => Binary (Effect a e)
deriving instance Generic (Decision s e a r)
instance (Binary s, Binary e, Binary a, Binary r) => Binary (Decision s e a r)
deriving instance Generic (Fault err)
instance (Binary err) => Binary (Fault err)
deriving instance Generic (Disposition err r)
instance (Binary err, Binary r) => Binary (Disposition err r)
deriving instance Generic RunId
instance Binary RunId
deriving instance Generic EffectId
instance Binary EffectId
deriving instance Generic Attempt
instance Binary Attempt
deriving instance Generic TimerKind
instance Binary TimerKind
deriving instance Generic (Phase e)
instance Binary e => Binary (Phase e)
deriving instance Generic (Status s err r)
instance (Binary s, Binary err, Binary r) => Binary (Status s err r)
