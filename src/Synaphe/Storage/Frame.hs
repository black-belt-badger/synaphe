{-# LANGUAGE PatternSynonyms, ViewPatterns, DeriveGeneric #-}
-- Packed in memory. The bidirectional constructor and the binary format
-- (length followed by octets) preserve the existing host contract.
module Synaphe.Storage.Frame (Frame(Frame)) where
import qualified Data.ByteString as B
import Data.Binary (Binary)
import Data.Word (Word8)
import GHC.Generics (Generic)
import Numeric.Natural (Natural)

data Frame = Packed String Natural !B.ByteString deriving (Eq,Generic)
instance Binary Frame

pattern Frame :: String -> Natural -> [Word8] -> Frame
pattern Frame tag version bytes <- Packed tag version (B.unpack -> bytes)
  where Frame tag version bytes = Packed tag version (B.pack bytes)
{-# COMPLETE Frame #-}

instance Show Frame where
  showsPrec p (Frame tag v bs) = showParen (p>10) $
    showString "Frame " . showsPrec 11 tag . showChar ' ' . showsPrec 11 v . showChar ' ' . showsPrec 11 bs
