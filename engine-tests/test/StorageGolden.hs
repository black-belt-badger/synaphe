-- These application frames were emitted by the original v0.6.0 registrations.
-- Do not regenerate them from the decoder under test.
module StorageGolden (tests) where

import Control.Monad (unless)
import qualified Approval as A
import qualified FX as F
import qualified Purchasing as P
import qualified Saga as S
import qualified Simulator as Ref
import StartDemo (orderInputs,right)
import StoragePrograms (ai,fx,readAction)
import Synaphe.Storage
import Synaphe.Storage.Program

approved :: Frame
approved = Frame "ai-input" 1 [1,0,0,0,0,0,42,0,0,0,0,1,0,0,0,0,0,0,0,7,112,117,98,108,105,115,104,0,0,0,0,0,0,0,1,0,0,0,0,0,0,0,7,100,114,97,102,116,45,55]

denied :: Frame
denied = Frame "ai-input" 1 [2,0,0,0,0,0,42,0,0,0,0,1,0,0,0,0,0,0,0,7,112,117,98,108,105,115,104,0,0,0,0,0,0,0,1,0,0,0,0,0,0,0,7,100,114,97,102,116,45,55]

ask :: Frame
ask = Frame "ask" 1 [0,0,0,0,42,0,0,0,0,1,0,0,0,0,0,0,0,7,100,114,97,102,116,45,55]

declined :: Frame
declined = Frame "ai-result" 1 [2]

guest :: Frame
guest = Frame "ai-refusal" 1 [1]

purchase :: Frame
purchase = Frame "purchase" 1 [0,0,0,0,101,0,0,0,3,232,0,0,0,0,0,0,0,8,66,111,111,107,115,104,111,112,0,0,0,0,7,0,0,0,0,0,0,0,8,66,111,111,107,115,104,111,112,0,0,0,0,7,0,0,0,0,0,0,0,1,66,0,0,0,0,0,0,0,8,66,111,111,107,115,104,111,112,0,0,0,0,7,0,0,0,0,3,232,0,0,0,43,22,0,0,0,0,0,0,0,0,0,7]

trade :: Frame
trade = Frame "fx-action" 1 [1,0,0,0,0,0,0,0,8,66,111,111,107,115,104,111,112,0,0,0,0,7,0,0,0,0,0,0,0,1,66,0,0,0,0,0,0,0,8,66,111,111,107,115,104,111,112,0,0,0,0,7,0,0,0,0,3,232,0,0,0,43,22,0,0,0,0,0,0,0,0,0,7]

filled :: Frame
filled = Frame "fx-input" 1 [1,0,0,0,0,0,0,0,0,8,66,111,111,107,115,104,111,112,0,0,0,0,7,0,0,0,0,0,0,0,1,66,0,0,0,0,0,0,0,8,66,111,111,107,115,104,111,112,0,0,0,0,7,0,0,0,0,3,232,0,0,0,43,22,0,0,0,0,0,0,0,0,0,7,0,0,0,0,6]

bought :: Frame
bought = Frame "fx-result" 1 [7]

tests :: IO ()
tests = do
  let yes = A.Approved A.Owner A.example
      no = A.Denied A.Owner A.example
      agrees decoder = decoder approved == Right yes && decoder denied == Right no
      swap event = case event of
        A.Approved who p -> A.Denied who p
        A.Denied who p -> A.Approved who p
        other -> other
      drift = ai { eventOf = fmap swap . eventOf ai, putEvent = putEvent ai . swap }
  unless (agrees (eventOf ai) && putEvent ai yes == approved && putEvent ai no == denied &&
          putAction ai (A.AskModel A.draft) == ask && putResult ai A.Declined == declined &&
          putError ai A.Unauthorised == guest) (fail "historical AI meaning changed")
  -- A two-way swap preserves every round trip but violates historical meaning.
  unless (not (agrees (eventOf drift)) && fmap (putEvent drift) (eventOf drift approved) == Right approved)
    (fail "same-tag negative control")
  (p@(P.Purchase _ _ order),_,_) <- orderInputs
  ((_,bank),_,_) <- right (Ref.prepare Ref.Printer)
  (_,fill) <- right (F.execute (F.Tick 6) order bank)
  unless (inputOf fx purchase == Right p && eventOf fx filled == Right (S.BankReply fill) &&
          readAction trade == Right (S.Submit order) && putResult fx S.Purchased == bought)
    (fail "historical FX meaning changed")
  putStrLn "Storage: nine v0.6.0 application frames passed. Historical approval caught a round-trip-preserving codec swap."
