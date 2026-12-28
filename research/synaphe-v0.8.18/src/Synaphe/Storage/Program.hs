{-# LANGUAGE ExistentialQuantification #-}
-- Host registration and canonical fixture codecs, shared by every driver.
module Synaphe.Storage.Program
  ( Spec(..), Program(..), Registration(..), Inverse(..), programFormat, formatOf, frame, unframe, cancelBody ) where

import Data.Binary (Binary, encode, decodeOrFail)
import qualified Data.ByteString.Lazy as B
import qualified Synaphe as S
import Synaphe.Storage

frame :: Binary a => String -> a -> Frame
frame name = Frame name 1 . B.unpack . encode

unframe :: Binary a => String -> Frame -> Either Failure a
unframe name (Frame tag ver bytes)
  | name /= tag || ver /= 1 = Left Incompatible
  | otherwise = case decodeOrFail (B.pack bytes) of
      Right (rest,_,x) | B.null rest && B.unpack (encode x) == bytes -> Right x
      _ -> Left Corrupt

-- Only initial inputs and incoming events need decoders. Other values are
-- deterministic outputs whose canonical witnesses are compared during replay.
data Spec i s e a err r = Spec
  { workflow :: S.Workflow i s e a err r
  , identify :: i -> Start
  , inputOf :: Frame -> Either Failure i
  , eventOf :: Frame -> Either Failure e
  , putEvent :: e -> Frame
  , putState :: s -> Frame
  , putAction :: a -> Frame
  , putError :: err -> Frame
  , putResult :: r -> Frame
  }

-- Trusted-host opt-in. The ordinary constructor and workflow Spec stay unchanged.
-- Both audit and reconstruction are derived from this one executable.
data Inverse i s a err r = (Eq i, Eq s, Eq a, Eq err, Eq r) =>
  Inverse (Frame -> Either Failure s) (Frame -> Either Failure a)
          (Frame -> Either Failure err) (Frame -> Either Failure r)

data Registration = forall i s e a err r. Eq e =>
  Registration (Spec i s e a err r) (Inverse i s a err r)

data Program = forall i s e a err r. Eq e => Program (Spec i s e a err r)
             | Registered Registration

programFormat :: Program -> Format
programFormat (Program spec) = formatOf spec
programFormat (Registered (Registration spec _)) = formatOf spec

formatOf :: Spec i s e a err r -> Format
formatOf spec = Format (S.definition (workflow spec)) 6 1

cancelBody :: Frame
cancelBody = frame "cancel" ()
