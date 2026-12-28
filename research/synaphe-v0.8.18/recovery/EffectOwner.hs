{-# LANGUAGE CPP #-}
{-# LANGUAGE OverloadedStrings #-}
-- Fixed-primary FX and AI reference provider. One isolated tenant per database.
module EffectOwner (independent, install, advanceClock, current, bindingExists, tryRegister, register, receive, lookupFinal, matches, budget, publisher) where

import Control.Exception (IOException, bracket, catch)
import qualified Witness
import Control.Monad (unless,void,when)
import Data.List (isPrefixOf)
import qualified Database.SQLite.Simple as S
import qualified Database.PostgreSQL.Simple as Q
import Database.PostgreSQL.Simple.Types (Binary(..))
import qualified Data.ByteString as BS
import qualified Data.ByteString.Char8 as C
import qualified Data.Binary as Bin
import qualified Data.ByteString.Lazy as BL
import System.Environment (getEnv)
import System.Posix.Signals (raiseSignal,sigKILL)
import qualified Budget as B
import qualified FX as F
import qualified Saga as S
import qualified Approval as A
import qualified Publisher as P
import qualified Publisher.Internal as PI
import qualified Simulator as Ref
import qualified Receivers as R
import StartDemo (right)
import StoragePrograms
import Synaphe (Label(..))
import Synaphe.Storage
import Synaphe.Storage.Program

independent :: Bool
#ifdef INDEPENDENT_OWNER
independent = True
#else
independent = False
#endif

connection :: (Q.Connection -> IO a) -> IO a
connection action = do
  dsn <- getEnv "SYNAPHE_EFFECT_DSN"
  unless (not (null dsn)) (fail "missing effect owner")
  bracket (Q.connectPostgreSQL (C.pack dsn)) Q.close action

identity :: Q.Connection -> IO String
identity c = do
  [Q.Only ident] <- Q.query_ c "SELECT system_identifier::text||'/'||oid::text||'/'||extract(epoch from pg_postmaster_start_time())::text FROM pg_control_system(),pg_database WHERE datname=current_database() AND NOT pg_is_in_recovery() AND current_setting('fsync')='on'"
  pure ident

durable :: Q.Connection -> IO ()
durable c = do
  [Q.Only mode] <- Q.query_ c "SHOW synchronous_commit"
  unless ((mode :: String) == "remote_apply") $ void $ Q.execute_ c "SET LOCAL synchronous_commit=on"

install :: IO ()
install = connection $ \c -> do
  ident <- Q.withTransaction c $ do
    durable c
    void $ Q.execute_ c "CREATE SCHEMA effect_owner"
    void $ Q.execute_ c "CREATE TABLE effect_owner.account(id integer PRIMARY KEY CHECK(id=1), budget bytea NOT NULL, bookings integer NOT NULL, clock bigint NOT NULL CHECK(clock>=0))"
    b <- right (B.open 200000)
    void $ Q.execute c "INSERT INTO effect_owner.account VALUES(1,?,0,6)" (Q.Only (Binary (R.encode (budgetData b))))
    void $ Q.execute_ c "CREATE TABLE effect_owner.exposure(op bytea PRIMARY KEY, business text UNIQUE NOT NULL, body bytea NOT NULL)"
    void $ Q.execute_ c "CREATE TABLE effect_owner.decision(business text PRIMARY KEY, op bytea UNIQUE NOT NULL, body bytea NOT NULL, answer bytea NOT NULL, kind text NOT NULL, publications integer NOT NULL CHECK(publications IN (0,1)))"
    boot <- identity c
    void $ Q.execute_ c "CREATE TABLE effect_owner.authority(id integer PRIMARY KEY CHECK(id=1),boot text NOT NULL,token text NOT NULL,seal text)"
    void $ Q.execute c "INSERT INTO effect_owner.authority VALUES(1,?,?,NULL)" (boot,boot)
    pure boot
  putStrLn ident

owner :: (Q.Connection -> IO a) -> IO a
owner = operation "" BS.empty

operation :: String -> BS.ByteString -> (Q.Connection -> IO a) -> IO a
operation verb packet action = connection $ \c -> do
  expected <- getEnv "SYNAPHE_EFFECT_OWNER"
  let perform = do
        durable c
        actual <- identity c
        [Q.Only installed] <- Q.query_ c "SELECT to_regclass('effect_owner.authority') IS NOT NULL"
        unless installed (fail "effect owner is not current")
        permitted <- Q.query c "SELECT id FROM effect_owner.authority WHERE id=1 AND boot=? AND token=? AND seal IS NULL FOR SHARE" (actual,expected)
        unless (permitted==[Q.Only (1::Int)]) (fail "effect owner is not current")
        action c
  if "w18/" `isPrefixOf` expected
    then Witness.guarded c expected (identity c) verb packet perform
    else if "w15/" `isPrefixOf` expected
      then fail "resolve legacy enrollment with the registered version first"
      else Q.withTransaction c perform

-- The deterministic bank can receive an order after the quote expires.
-- Advance its clock through the same gate as every other row mutation.
advanceClock :: F.Tick -> IO ()
advanceClock t@(F.Tick n) = operation "clock" (encode t) $ \c -> do
  changed <- Q.execute c "UPDATE effect_owner.account SET clock=? WHERE id=1 AND clock<=?" (n,n)
  unless (changed==1) (fail "provider clock regression")

current :: IO Bool
current = (check `catch` unavailableIO) `catch` unavailableSQL `catch` unavailableWitness
  where
    unavailableIO :: IOException -> IO Bool
    unavailableIO _ = pure False
    unavailableSQL :: Q.SqlError -> IO Bool
    unavailableSQL _ = pure False
    unavailableWitness :: S.SQLError -> IO Bool
    unavailableWitness _ = pure False
    check = owner $ \c -> do
      [Q.Only ok] <- Q.query_ c "SELECT EXISTS(SELECT 1 FROM effect_owner.account WHERE id=1)"
      pure ok

readBudget :: Q.Connection -> IO (B.Budget,Int)
readBudget c = do
  [(raw,n)] <- Q.query_ c "SELECT budget,bookings FROM effect_owner.account WHERE id=1"
  b <- right (loadBudget (R.decode raw))
  pure (b,n)

budget :: IO (B.Budget,Int)
budget = owner readBudget

publisher :: IO (P.Ledger,Int)
publisher = owner $ \c -> do
  rows <- Q.query_ c "SELECT answer,publications FROM effect_owner.decision WHERE kind='tool'"
  proofs <- mapM (\(raw,n) -> do
      A.Reported p <- right (eventOf ai (R.decode raw))
      pure (p,n)) rows
  pure (PI.Ledger (map fst proofs) (sum (map snd proofs)),length rows)

encode :: Bin.Binary a => a -> BS.ByteString
encode = BL.toStrict . Bin.encode

lookupFinal :: (OperationKey,Frame) -> IO (Maybe Frame)
lookupFinal (key@(OperationKey _ _ (Label label)),body) = owner $ \c -> do
  let op=Binary (encode key)
  business <- businessKey label body
  [Q.Only bound] <- Q.query c "SELECT EXISTS(SELECT 1 FROM effect_owner.exposure WHERE op=? AND business=? AND body=?)" (op,business,Binary (encode body))
  unless bound (fail "unknown transport binding")
  rows <- Q.query c "SELECT answer FROM effect_owner.decision WHERE op=? AND business=? AND body=?" (op,business,Binary (encode body))
  case rows of
    [] -> pure Nothing
    [Q.Only a] -> pure (Just (R.decode a))
    _ -> fail "ambiguous provider decision"

matches :: OperationKey -> Frame -> Frame -> IO Bool
matches k b a = owner $ \c -> do
  [Q.Only ok] <- Q.query c "SELECT EXISTS(SELECT 1 FROM effect_owner.decision WHERE op=? AND body=? AND answer=?)"
                  (Binary (encode k),Binary (encode b),Binary (encode a))
  pure ok

businessKey :: String -> Frame -> IO String
businessKey label body = case label of
  "tool" -> do
    grant <- right (readTool body)
    let A.Proposal call revision _ _=A.authorizedProposal grant
    pure ("tool/"++show (call,revision))
  "order" -> do
    S.Submit (F.Order ident _) <- right (readAction body)
    pure ("order/"++show ident)
  _ -> do
    S.Change cmd <- right (readAction body)
    case (label,cmd) of
      ("reserve",B.Reserve k _) -> pure ("reserve/"++show k)
      ("finish",B.Book k) -> pure ("finish/"++show k)
      ("finish",B.Release k) -> pure ("finish/"++show k)
      _ -> fail "changed budget operation"

bindingExists :: (OperationKey,Frame) -> IO (Maybe Bool)
bindingExists (key@(OperationKey _ _ (Label label)),body) = (check `catch` unavailableIO) `catch` unavailableSQL `catch` unavailableWitness
  where
    unavailableIO :: IOException -> IO (Maybe Bool)
    unavailableIO _ = pure Nothing
    unavailableSQL :: Q.SqlError -> IO (Maybe Bool)
    unavailableSQL _ = pure Nothing
    unavailableWitness :: S.SQLError -> IO (Maybe Bool)
    unavailableWitness _ = pure Nothing
    check = owner $ \c -> do
      business <- businessKey label body
      [Q.Only ok] <- Q.query c "SELECT EXISTS(SELECT 1 FROM effect_owner.exposure WHERE op=? AND business=? AND body=?)" (Binary (encode key),business,Binary (encode body))
      pure (Just ok)

tryRegister :: (OperationKey,Frame) -> IO Bool
tryRegister packet = ((register packet >> pure True) `catch` unavailableIO) `catch` unavailableSQL `catch` unavailableWitness
  where
    unavailableIO :: IOException -> IO Bool
    unavailableIO _ = pure False
    unavailableSQL :: Q.SqlError -> IO Bool
    unavailableSQL _ = pure False
    unavailableWitness :: S.SQLError -> IO Bool
    unavailableWitness _ = pure False

register :: (OperationKey,Frame) -> IO ()
register (key@(OperationKey _ _ (Label label)),body) = operation "register" (encode (key,body)) $ \c -> do
  business <- businessKey label body
  let fields=(Binary (encode key),business,Binary (encode body))
  void $ Q.execute c "INSERT INTO effect_owner.exposure VALUES(?,?,?) ON CONFLICT DO NOTHING" fields
  [Q.Only ok] <- Q.query c "SELECT EXISTS(SELECT 1 FROM effect_owner.exposure WHERE op=? AND business=? AND body=?)" fields
  unless ok (fail "conflicting transport identity")

receive :: String -> String -> (OperationKey,Frame) -> IO Frame
receive verb cut (key@(OperationKey _ _ (Label label)),body) = do
  unless (if label=="tool" then verb `elem` ["tool","delayed","settle"] else label==verb)
    (fail "wrong provider verb")
  business <- businessKey label body
  answer <- operation verb (encode (key,body)) $ \c -> do
    [Q.Only now] <- Q.query_ c "SELECT clock FROM effect_owner.account WHERE id=1 FOR UPDATE"
    let op=Binary (encode key)
        payload=Binary (encode body)
    [Q.Only bound] <- Q.query c "SELECT EXISTS(SELECT 1 FROM effect_owner.exposure WHERE op=? AND business=? AND body=?)" (op,business,payload)
    unless bound (fail "unregistered transport")
    prior <- Q.query c "SELECT business,op,body,answer FROM effect_owner.decision WHERE business=? OR op=?" (business,op)
    result <- case prior of
      [] -> do
        (response,writes) <- first c (fromIntegral (now::Integer))
        void $ Q.execute c "INSERT INTO effect_owner.decision VALUES(?,?,?,?,?,?)"
          (business,op,payload,Binary (R.encode response),label,writes::Int)
        pure response
      [(bid,k,b,a)] | (bid,Binary k,Binary b)==(business,op,payload) ->
        if label=="reserve" then fst <$> first c (fromIntegral now) else pure (R.decode a)
      _ -> fail "effect binding conflict"
    when (verb=="finish") $ void $ Q.execute_ c "UPDATE effect_owner.account SET bookings=bookings+1 WHERE id=1"
    when (cut=="before") (raiseSignal sigKILL)
    pure result
  when (cut=="after") (raiseSignal sigKILL)
  pure answer
  where
    first c now = case label of
      "tool" -> do
        grant <- right (readTool body)
        (next,proof) <- right $ if verb=="settle" then P.refuseOrReport (A.authorizedProposal grant) P.empty else P.publish now grant P.empty
        pure (putEvent ai (A.Reported proof),P.writes next)
      "order" -> do
        S.Submit order <- right (readAction body)
        ((_,bank),_,_) <- right (Ref.prepare Ref.Printer)
        (_,report) <- right (F.execute (F.Tick (toInteger now)) order bank)
        pure (putEvent fx (S.BankReply report),0)
      _ -> do
        S.Change command <- right (readAction body)
        (old,_) <- readBudget c
        (next,receipt) <- right (B.apply (B.version old) command old)
        void $ Q.execute c "UPDATE effect_owner.account SET budget=? WHERE id=1" (Q.Only (Binary (R.encode (budgetData next))))
        pure (putEvent fx (S.BudgetReply receipt),0)
