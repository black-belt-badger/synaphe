{-# LANGUAGE OverloadedStrings #-}
-- Demonstration receivers have a different file and commit independently.
-- One budget and one publication key per isolated scenario.
module Receivers where
import Control.Monad (unless)
import qualified Data.Binary as Bin
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as BL
import qualified Database.SQLite.Simple as Q
import qualified Approval as A
import qualified Budget as B
import qualified Publisher as P
import qualified Publisher.Internal as Internal
import qualified Saga as S
import StartDemo (right)
import StoragePrograms
import Synaphe.Storage
import Synaphe.Storage.Program

encode :: Frame -> BS.ByteString
encode = BL.toStrict . Bin.encode

decode :: BS.ByteString -> Frame
decode = Bin.decode . BL.fromStrict

receiver :: (Q.Connection -> IO a) -> IO a
receiver f = Q.withConnection "receiver.sqlite" $ \c -> do
  Q.execute_ c "PRAGMA synchronous=EXTRA"
  Q.withImmediateTransaction c (f c)

initializeReceivers :: IO ()
initializeReceivers = receiver $ \c -> do
  Q.execute_ c "CREATE TABLE budget(id INTEGER PRIMARY KEY, data BLOB, book_calls INTEGER)"
  b <- right (B.open 200000)
  Q.execute c "INSERT INTO budget VALUES(1,?,0)" (Q.Only (encode (budgetData b)))
  Q.execute_ c "CREATE TABLE publisher(id INTEGER PRIMARY KEY, proof BLOB, writes INTEGER, calls INTEGER)"
  Q.execute_ c "INSERT INTO publisher VALUES(1,NULL,0,0)"

readBudget :: Q.Connection -> IO (B.Budget,Int)
readBudget c = do
  [(bytes,n)] <- Q.query_ c "SELECT data,book_calls FROM budget WHERE id=1"
  b <- right (loadBudget (decode bytes))
  pure (b,n)

change :: Frame -> IO Frame
change body = receiver $ \c -> do
  S.Change command <- right (readAction body)
  (old,calls) <- readBudget c
  (new,receipt) <- right (B.apply (B.version old) command old)
  let newCalls = case command of B.Book _ -> calls+1; _ -> calls
  Q.execute c "UPDATE budget SET data=?,book_calls=? WHERE id=1" (encode (budgetData new),newCalls)
  pure (putEvent fx (S.BudgetReply receipt))

-- Reconstruct the receiver's one-key ledger from its stored final proof.
readPublisher :: Q.Connection -> IO (P.Ledger,Int)
readPublisher c = do
  [(bytes,writes,calls)] <- Q.query_ c "SELECT proof,writes,calls FROM publisher WHERE id=1"
  case bytes of
    Nothing -> do
      unless (writes == 0) (fail "missing publication proof")
      pure (P.empty,calls)
    Just bs -> do
      A.Reported proof <- right (eventOf ai (decode bs))
      pure (Internal.Ledger [proof] writes,calls)

publisher :: Maybe Frame -> IO P.Proof
publisher job = receiver $ \c -> do
  (prior,calls) <- readPublisher c
  (new,proof,n) <- case job of
    Just body -> do
      auth <- right (readTool body)
      unless (A.issuedAt auth == 4 && A.validUntil auth == 9) (fail "wrong authorization window")
      (ledger,p) <- right (P.publish 6 auth prior)
      pure (ledger,p,calls+1)
    Nothing -> do
      (ledger,p) <- right (P.refuseOrReport A.example prior)
      pure (ledger,p,calls)
  Q.execute c "UPDATE publisher SET proof=?,writes=?,calls=? WHERE id=1"
    (encode (putEvent ai (A.Reported proof)),P.writes new,n)
  pure proof
