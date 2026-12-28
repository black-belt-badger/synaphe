{-# LANGUAGE OverloadedStrings, ScopedTypeVariables #-}
module Synaphe.Storage.SQLite.SQL where

import Control.Concurrent (threadDelay)
import Control.Exception
import Control.Monad (unless,when)
import Data.Binary (Binary, encode, decodeOrFail)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as BL
import Data.IORef
import Data.Int (Int64)
import qualified Data.Map.Strict as Map
import Data.String (fromString)
import qualified Database.SQLite.Simple as Q
import Database.SQLite.Simple (Connection, Only(..))
import Numeric.Natural (Natural)
import System.Directory (doesFileExist, makeAbsolute)
import Synaphe (Time)
import Synaphe.Storage
import qualified Synaphe.Storage.Backend as K

data Clock = Manual | Sampled String (IO Time)
data Phase = Prepare | ReadSnapshot | AcquireWriter | ReadFacts | InstallBatch
           | Commit | Acknowledge | Close deriving (Eq,Show)
data Proof = NoWrite | RolledBack | Committed | Unresolved deriving (Eq,Show)
data Advice = RetrySame | ResolveReceipt | FixConfiguration | RestoreCapacity
            | StopAuthority | DoNotRetry deriving (Eq,Show)
data Cause = Cause Failure (Maybe Q.Error) deriving (Eq,Show)
data Incident = Incident
  { phase :: Phase, cause :: Cause, proof :: Proof
  , cleanup :: Maybe Cause, advice :: Advice } deriving (Eq,Show)

recommend :: Proof -> Failure -> Advice
recommend Unresolved _ = ResolveReceipt
recommend Committed _ = ResolveReceipt
recommend _ e = case e of
  Contended -> RetrySame
  StorageFull -> RestoreCapacity
  Exhausted -> RestoreCapacity
  Incompatible -> FixConfiguration
  Unauthorized -> FixConfiguration
  InvalidPage -> DoNotRetry
  MissingRun -> DoNotRetry
  _ -> StopAuthority

data Stop = Stop Failure deriving Show
instance Exception Stop
stop :: Failure -> IO a
stop = throwIO . Stop
checked :: Either Failure a -> IO a
checked = either stop pure

classify :: Q.Error -> Failure
classify err = case err of
  Q.ErrorBusy -> Contended
  Q.ErrorLocked -> Locked
  Q.ErrorCorrupt -> Corrupt
  Q.ErrorNotADatabase -> Corrupt
  Q.ErrorConstraint -> ConstraintViolation
  Q.ErrorSchema -> SchemaMismatch
  Q.ErrorReadOnly -> StorageIO
  Q.ErrorIO -> StorageIO
  Q.ErrorFull -> StorageFull
  _ -> Unavailable

-- Preserve the code reported by the binding. Do not mask cancellation.
capture :: IO a -> IO (Either Cause a)
capture io = (Right <$> io) `catches`
  [ Handler (\(Stop f) -> pure (Left (Cause f Nothing)))
  , Handler (\(_ :: IOException) -> pure (Left (Cause StorageIO Nothing)))
  , Handler (\(_ :: Q.ResultError) -> pure (Left (Cause Corrupt Nothing)))
  , Handler (\(err :: Q.SQLError) -> let code = Q.sqlError err
                                  in pure (Left (Cause (classify code) (Just code)))) ]

attempt :: IO a -> IO (Either Failure a)
attempt io = either (\(Cause f _) -> Left f) Right <$> capture io

-- One retry allowance per public operation, shared across statements.
type Budget = IORef Int
waitLock :: Budget -> IO a -> IO a
waitLock budget action = action `catch` \err -> do
  n <- readIORef budget
  if Q.sqlError err == Q.ErrorBusy && n > 0 then do
    writeIORef budget (n-1)
    threadDelay (min 20000 (500 + (300 - min n 300) * 250))
    waitLock budget action
  else throwIO err

type Bytes = BS.ByteString
pack :: Binary a => a -> Bytes
pack = BL.toStrict . encode
unpack :: Binary a => Bytes -> IO a
unpack bytes = case decodeOrFail (BL.fromStrict bytes) of
  Right (rest,_,x) | BL.null rest && pack x == bytes -> pure x
  _ -> stop Corrupt

number :: Natural -> IO Int64
number n | n > fromIntegral (maxBound :: Int64) = stop Exhausted
         | otherwise = pure (fromIntegral n)
natural :: Int64 -> IO Natural
natural i | i < 0 = stop Corrupt
          | otherwise = pure (fromIntegral i)
single :: [a] -> IO a
single [x] = pure x
single _ = stop Corrupt
optional :: [a] -> IO (Maybe a)
optional [] = pure Nothing
optional rows = Just <$> single rows

data Trace = Rebuild Run Int | Extend Run Int | Gate | RetryHead | Candidates Int
           | CommitBlocked | RollingBack deriving (Eq,Show)
data SQLite = SQLite
  { pathOf :: FilePath, backendOf :: K.Backend, clockOf :: Clock
  , incarnation :: Bytes, cache :: IORef (Map.Map Run K.StoredRun)
  , traceStep :: Trace -> IO (), retries :: Int
  , beforeInstall :: Connection -> IO () }

newHandle :: FilePath -> K.Backend -> Clock -> IO SQLite
newHandle path backend clock = do
  when (null path || path == ":memory:" || '\0' `elem` path) (stop Incompatible)
  file <- makeAbsolute path
  ref <- newIORef Map.empty
  pure (SQLite file backend clock BS.empty ref (const (pure ())) 300 (const (pure ())))

clockName :: Clock -> Bytes
clockName Manual = pack (Nothing :: Maybe String)
clockName (Sampled name _) = pack (Just name)

sample :: SQLite -> Time -> IO Time
sample store t = case clockOf store of
  Manual -> pure t
  Sampled _ readClock -> do
    now <- readClock
    when (now < t) (stop ClockRegression)
    _ <- number now
    pure now

-- Both files must use a real rollback journal. COMMIT covers the pair.
connection :: SQLite -> Bool -> Budget -> (Connection -> IO a) -> IO a
connection store creating budget use = do
  let path = pathOf store
      witness = path ++ ".continuity"
  mainExists <- doesFileExist path
  otherExists <- doesFileExist witness
  unless (creating || mainExists) (stop Incomplete)
  when (creating && otherExists) (stop Incompatible)
  Q.withConnection path $ \db -> do
    let retry = waitLock budget
    Only (version :: Int) <- retry (Q.query_ db "PRAGMA user_version") >>= single
    if creating then do
      Only (n :: Int) <- retry (Q.query_ db "SELECT count(*) FROM sqlite_schema") >>= single
      unless (n == 0 && version == 0) (stop Incompatible)
    else do
      unless (version == 2 || version == 3) (stop Incompatible)
      unless otherExists (stop Incomplete)
    retry (Q.execute db "ATTACH DATABASE ? AS continuity" (Only witness))
    retry (Q.execute_ db "PRAGMA main.synchronous=EXTRA")
    retry (Q.execute_ db "PRAGMA continuity.synchronous=EXTRA")
    Q.execute_ db "PRAGMA foreign_keys=ON"
    let mode sql = do
          Only (journal :: String) <- retry (Q.query_ db sql) >>= single
          unless (journal == "delete") (stop Incompatible)
        setting sql expected = do
          Only (n :: Int) <- retry (Q.query_ db sql) >>= single
          unless (n == expected) (stop Incompatible)
    mode "PRAGMA main.journal_mode"
    mode "PRAGMA continuity.journal_mode"
    setting "PRAGMA main.synchronous" 3
    setting "PRAGMA continuity.synchronous" 3
    setting "PRAGMA foreign_keys" 1
    use db

-- An independently retained witness catches a missing or rewound main
-- file. Triggers dirty the local stamp on every protected SQL mutation,
-- even when issued by a different connection. Only a managed transaction
-- copies the new stamp into the attached witness just before COMMIT.
tables :: [Q.Query]
tables =
  [ "CREATE TABLE metadata(id INTEGER PRIMARY KEY CHECK(id=1),authority BLOB NOT NULL,epoch BLOB NOT NULL,clock BLOB NOT NULL,tick INTEGER NOT NULL CHECK(tick>=0),total INTEGER NOT NULL CHECK(total>=0)) STRICT"
  , "CREATE TABLE runs(rid INTEGER PRIMARY KEY CHECK(rid>0),head INTEGER NOT NULL CHECK(head>0),business BLOB NOT NULL UNIQUE,binding BLOB NOT NULL) STRICT"
  , "CREATE TABLE owners(resource BLOB PRIMARY KEY,rid INTEGER NOT NULL REFERENCES runs) STRICT"
  , "CREATE TABLE messages(message BLOB PRIMARY KEY,rid INTEGER NOT NULL REFERENCES runs) STRICT"
  , "CREATE TABLE operations(pos INTEGER PRIMARY KEY CHECK(pos>0),op BLOB NOT NULL UNIQUE,rid INTEGER REFERENCES runs,step INTEGER,body BLOB NOT NULL,UNIQUE(rid,step),CHECK((rid IS NULL AND step IS NULL) OR (rid IS NOT NULL AND step IS NOT NULL AND step>0))) STRICT"
  , "CREATE TABLE work(rid INTEGER PRIMARY KEY REFERENCES runs,head INTEGER NOT NULL,active INTEGER) STRICT"
  , "CREATE INDEX runnable ON work(active,rid) WHERE active IS NOT NULL"
  , "CREATE TABLE schedule(rid INTEGER REFERENCES runs,tick INTEGER,reason BLOB NOT NULL,future INTEGER NOT NULL,PRIMARY KEY(rid,tick)) STRICT, WITHOUT ROWID"
  , "CREATE INDEX wakeups ON schedule(tick) WHERE future=1"
  , "CREATE TABLE marker(id INTEGER PRIMARY KEY CHECK(id=1),instance BLOB NOT NULL,stamp BLOB NOT NULL) STRICT" ]

triggers :: [Q.Query]
triggers =
  [fromString ("CREATE TRIGGER mark_" ++ table ++ "_" ++ op ++ " AFTER " ++ op ++
               " ON " ++ table ++ " BEGIN UPDATE marker SET stamp=randomblob(16) WHERE id=1; END")
  | table <- ["metadata","runs","owners","messages","operations","work","schedule"]
  , op <- ["INSERT","DELETE","UPDATE"]]

schema :: [Q.Query]
schema = tables ++ triggers ++
  [ "PRAGMA user_version=3"
  , "CREATE TABLE continuity.witness(id INTEGER PRIMARY KEY CHECK(id=1),instance BLOB NOT NULL,stamp BLOB NOT NULL,home BLOB NOT NULL,ddl INTEGER NOT NULL) STRICT"
  , "PRAGMA continuity.user_version=3"
  , "INSERT INTO marker VALUES(1,randomblob(16),randomblob(16))" ]

header :: SQLite -> Connection -> IO (Time,Int64,Bytes)
header = headerVersion 3

headerVersion :: Int -> SQLite -> Connection -> IO (Time,Int64,Bytes)
headerVersion expected store db = do
  let K.Backend a e _ = backendOf store
  Only (version :: Int) <- Q.query_ db "PRAGMA main.user_version" >>= single
  Only (other :: Int) <- Q.query_ db "PRAGMA continuity.user_version" >>= single
  unless (version == expected && other == expected) (stop Incompatible)
  Only (schemaNo :: Int64) <- Q.query_ db "PRAGMA main.schema_version" >>= single
  Only (guardNo :: Int) <- Q.query_ db "PRAGMA continuity.schema_version" >>= single
  unless (guardNo == 1) (stop SchemaMismatch)
  (uid,stamp,home,ddl) <- Q.query_ db
    "SELECT instance,stamp,home,ddl FROM continuity.witness WHERE id=1" >>= single
  unless (ddl == schemaNo) (stop SchemaMismatch)
  unless (home == pack (pathOf store) && (BS.null (incarnation store) || incarnation store == uid)) (stop Fenced)
  (auth,era,domain,t,total) <- Q.query_ db
    "SELECT authority,epoch,clock,tick,total FROM metadata WHERE id=1" >>= single
  unless (auth == pack a) (stop Unauthorized)
  unless (era == pack e) (stop Fenced)
  unless (domain == clockName (clockOf store)) (stop Incompatible)
  (actual,local) <- Q.query_ db "SELECT instance,stamp FROM marker WHERE id=1" >>= single
  unless (uid == actual && (stamp :: Bytes) == local && BS.length uid == 16 && BS.length stamp == 16)
    (stop Incomplete)
  when (total < 0) (stop Corrupt)
  now <- natural t
  pure (now,total,uid)

seal :: Connection -> IO ()
seal db = do
  Q.execute_ db "UPDATE continuity.witness SET stamp=(SELECT stamp FROM main.marker WHERE id=1) WHERE id=1"
  n <- Q.changes db
  unless (n == 1) (stop Incomplete)

snapshot :: SQLite -> Budget -> (Connection -> Time -> Int64 -> Bytes -> IO a) -> IO a
snapshot store budget use = connection store False budget $ \db -> do
  Q.execute_ db "BEGIN"
  (t,total,uid) <- waitLock budget (header store db)
  value <- use db t total uid
  Q.execute_ db "COMMIT"
  pure value
