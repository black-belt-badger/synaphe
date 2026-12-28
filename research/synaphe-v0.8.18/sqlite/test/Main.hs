{-# LANGUAGE OverloadedStrings, RankNTypes, ScopedTypeVariables #-}
module Main (main) where

import Control.Exception (bracket, try, throwIO, AsyncException(ThreadKilled))
import Control.Monad (unless,when,forM_)
import Data.IORef
import qualified Database.SQLite.Simple as Q
import System.Directory (getTemporaryDirectory, removeFile, doesFileExist)
import System.IO (hClose,openBinaryTempFile)
import Synaphe.Storage
import Synaphe.Storage.Backend (Backend(..))
import Synaphe.Storage.Conformance hiding (port,tick)
import Synaphe.Storage.Program (Program(..),identify)
import Synaphe.Storage.SQLite
import Synaphe.Storage.SQLite.Testing

temporary :: (FilePath -> IO a) -> IO a
temporary = bracket create discard
  where
    discard file = do
      removeFile file
      let witness = file ++ ".continuity"
      doesFileExist witness >>= flip when (removeFile witness)
    create = do
      dir <- getTemporaryDirectory
      (p,h) <- openBinaryTempFile dir "synaphe.sqlite"
      hClose h
      pure p

factory :: Factory
factory a e ps use = temporary $ \file -> do
  let config = Backend a e ps
      driver store = Driver (storage store) (advanceTo store) (lose store) $ do
        Right fresh <- reopen file config Manual
        pure (driver fresh)
  Right db <- initialize file config Manual
  use (driver db)

auth :: Authority
auth = Authority "sqlite"
backend :: Backend
backend = Backend auth (Epoch 1) [Program fixture]
start :: Request StartResult
start = Request auth (Epoch 1) (OpId "start") (StartOrLoad (identify fixture 10))

auditChecks :: IO ()
auditChecks = temporary $ \file -> do
  Right db <- initialize file backend Manual
  Left Incompatible <- initialize file backend Manual
  Applied (Created _) <- submit (storage db) start
  Left Unauthorized <- reopen file (Backend (Authority "elsewhere") (Epoch 1) [Program fixture]) Manual
  Left Fenced <- reopen file (Backend auth (Epoch 2) [Program fixture]) Manual
  Left Incompatible <- reopen file (Backend auth (Epoch 1) []) Manual
  Q.withConnection file $ \c -> do
    [Q.Only (version :: String)] <- Q.query_ c "SELECT sqlite_version()"
    [Q.Only journal] <- Q.query_ c "PRAGMA journal_mode"
    putStrLn ("SQLite " ++ version ++ ", journal " ++ journal ++ ", verified synchronous=EXTRA on driver connections.")
    Q.execute_ c "DELETE FROM owners"
  Left Incomplete <- reopen file backend Manual
  putStrLn "SQLite: initialization, authority, epoch, missing definition and lost owner index checked."

clockChecks :: IO ()
clockChecks = temporary $ \file -> do
  now <- newIORef 3
  let clock = Sampled "shop/ticks-v1" (readIORef now)
  Right db <- initialize file backend clock
  Applied (Created rid) <- submit (storage db) start
  Left Incompatible <- reopen file backend Manual
  Right fresh <- reopen file backend clock
  writeIORef now 2
  Left ClockRegression <- observe (storage fresh) (NextWork rid)
  Replayed (Created old) <- submit (storage fresh) start
  unless (old == rid) (fail "receipt changed")
  writeIORef now 5
  Right (Found (ClaimEffect _ _)) <- observe (storage fresh) (NextWork rid)
  putStrLn "SQLite: persisted floor, named clock domain and clock-independent receipt replay."

cuts :: IO ()
cuts = temporary $ \file -> do
  Right db <- initialize file backend Manual
  let fault target whereNow = if target == whereNow then ioError (userError "test cut") else pure ()
  Aborted StorageIO <- submitWith db (fault BeforeSQLCommit) start
  Right NotObserved <- observe (storage db) (Outcome start)
  InDoubt _ <- submitWith db (fault AfterSQLCommit) start
  Right other <- reopen file backend Manual
  Replayed (Created _) <- submit (storage other) start
  Q.withConnection file $ \c -> Q.execute_ c "DELETE FROM operations"
  Left Incomplete <- reopen file backend Manual
  putStrLn "SQLite: proved rollback before commit, uncertainty after commit, missing ledger rejected."

-- Exercise an actual SQLite statement failure after binding both the
-- business key and the order, before installing the operation receipt.
atomicity :: IO ()
atomicity = temporary $ \file -> do
  Right db <- initialize file backend Manual
  (Aborted ConstraintViolation,Just (Incident InstallBatch (Cause ConstraintViolation (Just _)) RolledBack Nothing StopAuthority))
    <- submitDetailed (abortReceipt db) start
  let Start key _ _ _ = identify fixture 10
  Right NotObserved <- observe (storage db) (Locate key)
  Right NotObserved <- observe (storage db) (Outcome start)
  Right clean <- reopen file backend Manual
  Applied (Created _) <- submit (storage clean) start
  -- Another process fences this handle between requests.
  Q.withConnection file $ \c -> Q.execute_ c "UPDATE metadata SET epoch=x'00'"
  Left Fenced <- observe (storage clean) (Outcome start)
  Aborted Fenced <- submit (storage clean) start
  putStrLn "SQLite: a real SQL abort rolled back ownership and start, stale handles fenced."

main :: IO ()
main = auditChecks >> clockChecks >> cuts >> atomicity >> locks >> prefixes >> wakeups >> pages >> timedPages >> missing >> conformance factory

req :: String -> Command a -> Request a
req name = Request auth (Epoch 1) (OpId name)

locks :: IO ()
locks = temporary $ \file -> do
  Right db <- initialize file backend Manual
  Applied (Created _) <- submit (storage db) start
  let next = req "next" (StartOrLoad (identify fixture 2))
      short = limitRetries db 0
  Q.withConnection file $ \other -> do
    Q.execute_ other "BEGIN IMMEDIATE"
    Replayed (Created _) <- submit (storage short) start
    (Aborted Contended,Just (Incident AcquireWriter (Cause Contended (Just Q.ErrorBusy)) NoWrite Nothing RetrySame))
      <- submitDetailed short next
    Q.execute_ other "ROLLBACK"
    Q.execute_ other "BEGIN"
    [Q.Only (1::Int)] <- Q.query_ other "SELECT count(*) FROM runs"
    (Aborted Contended,Just (Incident Commit (Cause Contended (Just Q.ErrorBusy)) RolledBack Nothing RetrySame))
      <- submitDetailed short next
    Right NotObserved <- observe (storage db) (Outcome next)
    let cut RollingBack = ioError (userError "rollback unreachable")
        cut _ = pure ()
    (InDoubt _,Just (Incident Commit (Cause Contended _) Unresolved (Just (Cause StorageIO _)) ResolveReceipt))
      <- submitDetailed (instrument short cut) next
    decisions <- newIORef (0::Int)
    let release CommitBlocked = Q.execute_ other "ROLLBACK"
        release Gate = modifyIORef' decisions (+1)
        release _ = pure ()
    (Applied (Created _),Nothing) <- submitDetailed (instrument db release) next
    1 <- readIORef decisions
    pure ()
  let third = req "third" (StartOrLoad (identify fixture 3))
      loseReply AfterSQLCommit = ioError (userError "lost")
      loseReply _ = pure ()
  (InDoubt _,Just (Incident Acknowledge (Cause StorageIO _) Committed Nothing ResolveReceipt))
    <- submitDiagnostic db loseReply third
  Replayed (Created _) <- submit (storage db) third
  let fourth = req "fourth" (StartOrLoad (identify fixture 4))
  Left ThreadKilled <- try (submitWith db (const (throwIO ThreadKilled)) fourth)
  Right NotObserved <- observe (storage db) (Outcome fourth)
  Right _ <- reopen file backend Manual
  putStrLn "SQLite: writer-free retry, real busy COMMIT, rollback proof, lost cleanup, same COMMIT retry, lost acknowledgement and cancellation."

prefixes :: IO ()
prefixes = temporary $ \file -> do
  Right db <- initialize file backend Manual
  Applied (Created rid) <- submit (storage db) start
  Right (Found (ClaimEffect rev label)) <- observe (storage db) (NextWork rid)
  let stale name = req name (Local rid (Rev 1) (Claim label))
  forM_ [1..32::Int] $ \i -> do
    Applied Stale <- submit (storage db) (stale (show i))
    pure ()
  Right cold <- reopen file backend Manual
  events <- newIORef []
  let trace event = do
        modifyIORef' events (event:)
        case event of
          Rebuild _ 33 -> do
            -- Pause cold replay. Even a zero-wait independent connection
            -- can commit here. A second write invalidates our run head.
            let port = storage (limitRetries db 0)
            Applied (Created _) <- submit port (req "other" (StartOrLoad (identify fixture 2)))
            Applied Stale <- submit port (stale "intervening")
            pure ()
          _ -> pure ()
      watched = storage (instrument cold trace)
  Applied Stale <- submit watched (stale "probe")
  Applied Stale <- submit watched (stale "warm")
  Replayed Stale <- submit watched (stale "probe")
  actual <- reverse <$> readIORef events
  unless (actual == [Rebuild rid 33,Gate,RetryHead,Extend rid 1,Gate,Extend rid 0,Gate])
    (fail ("unexpected replay path " ++ show actual))
  Right (Found v) <- observe watched (ByRun rid)
  unless (workflowRev v == rev) (fail "stale writes changed workflow")
  putStrLn ("SQLite: replay trace " ++ show actual ++ ". Independent writer committed during cold preparation.")

wakeups :: IO ()
wakeups = temporary $ \file -> do
  Right db <- initialize file backend Manual
  let port = storage db
      write name cmd = submit port (req name cmd)
  Applied (Created rid) <- submit port start
  Right (Found (ClaimEffect rev label)) <- observe port (NextWork rid)
  Applied (Right _) <- write "reserve" (Reserve rid label KeepOpen (Duration 1))
  Applied (Saved (Accepted (Turn _ _ _ (Just x)))) <- write "claim" (Local rid rev (Claim label))
  Applied (Right _) <- write "lease" (Acquire rid x (Worker "Alice") (Duration 2))
  let check tick reasons expected = do
        Right () <- advanceTo db tick
        [Q.Only (4::Int)] <- Q.withConnection file (\c -> Q.query_ c "SELECT head FROM runs")
        Right opened <- reopen file backend Manual
        let watched (Candidates _) = pure ()
            watched event = fail ("discovery did extra work " ++ show event)
        Right page <- discover (storage (instrument opened watched)) Nothing 1
        unless (page == Page reasons Nothing expected) (fail (show page))
  check 0 [] (Just 1)
  check 1 [] (Just 2)
  check 2 [Hint rid [RelayDue]] (Just 10)
  check 10 [Hint rid [Timer]] Nothing
  putStrLn "SQLite: four indexed answers at one run head, no replay during discovery."

pages :: IO ()
pages = temporary $ \file -> do
  Right db <- initialize file backend Manual
  let write i = submit (storage db) (req (show i) (StartOrLoad (identify fixture i)))
  forM_ [100..131] $ \i -> do
    Applied (Created _) <- write i
    pure ()
  Right cold <- reopen file backend Manual
  let check (Candidates n) | n <= 4 = pure ()
      check e = fail ("page exceeded budget " ++ show e)
      port = storage (instrument cold check)
      loop cur = do
        Right (Page hs next _) <- discover port cur 3
        rest <- maybe (pure []) (loop . Just) next
        pure ([r | Hint r _ <- hs] ++ rest)
  Left InvalidPage <- discover port Nothing 0
  Left InvalidPage <- discover port (Just (Cursor (Frame "bad" 0 []))) 1
  Right (Page first (Just k) _) <- discover port Nothing 3
  Applied (Created _) <- write 132
  remaining <- loop (Just k)
  unless ([r | Hint r _ <- first] ++ remaining == map Run [1..32]) (fail "sweep drift")
  Right () <- advanceTo db 10
  ids <- loop Nothing
  unless (ids == map Run [1..33]) (fail "missing tied deadline")
  temporary $ \other -> do
    Right fresh <- initialize other backend Manual
    Left InvalidPage <- discover (storage fresh) (Just k) 1
    pure ()
  putStrLn "SQLite: capped candidate reads, fixed sweep, tied deadlines, alien and invalid cursors."

missing :: IO ()
missing = do
  temporary $ \file -> do
    Right db <- initialize file backend Manual
    Q.withConnection file (\c -> Q.execute_ c "DROP TABLE messages")
    Left SchemaMismatch <- reopen file backend Manual
    Aborted SchemaMismatch <- submit (storage db) start
    pure ()
  temporary $ \file -> do
    Right db <- initialize file backend Manual
    Applied (Created _) <- submit (storage db) start
    removeFile (file ++ ".continuity")
    Left Incomplete <- reopen file backend Manual
    Left Incomplete <- observe (storage db) (Outcome start)
    Left Incompatible <- initialize file backend Manual
    False <- doesFileExist (file ++ ".continuity")
    pure ()
  putStrLn "SQLite: missing schema or witness refused. No silent reinitialization."

-- Mix immediate and future runnable rows. Many leases expire at the
-- same time, with another set of timers beyond those equal-time seeks.
timedPages :: IO ()
timedPages = temporary $ \file -> do
  Right db <- initialize file backend Manual
  let port = storage db
      send i key cmd = submit port (req (show i ++ key) cmd)
  forM_ [200..207] $ \i -> do
    Applied (Created rid) <- send i "start" (StartOrLoad (identify fixture i))
    when (i < 207) $ do
      Right (Found (ClaimEffect rev label)) <- observe port (NextWork rid)
      Applied (Saved (Accepted (Turn _ _ _ (Just x)))) <- send i "claim" (Local rid rev (Claim label))
      Applied (Right _) <- send i "lease" (Acquire rid x (Worker "Alice") (Duration (if i < 205 then 2 else 4)))
      pure ()
  let loop cur = do
        Right (Page hs next _) <- discover port cur 2
        rest <- maybe (pure []) (loop . Just) next
        pure (hs ++ rest)
      checkAt t expected = do
        Right () <- advanceTo db t
        actual <- loop Nothing
        unless (actual == expected) (fail (show actual))
      immediate = Hint (Run 8) [Unclaimed]
      due n = [Hint (Run i) [RelayDue] | i <- [1..n]]
  checkAt 0 [immediate]
  checkAt 2 (immediate:due 5)
  checkAt 4 (immediate:due 7)
  checkAt 10 [Hint (Run i) [Timer] | i <- 8:[1..7]]
  putStrLn "SQLite: mixed immediate and future candidates, equal-time seeks and subsequent deadlines."
