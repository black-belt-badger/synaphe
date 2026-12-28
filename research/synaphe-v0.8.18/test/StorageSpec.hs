-- Public port only. Each lost-response check replaces the entire in-memory
-- authority with a new one built from a strict byte string.
module StorageSpec (tests) where

import Control.Monad (unless)
import qualified Data.ByteString as BS
import qualified Synaphe.Storage.Conformance as C
import qualified Synaphe as S
import qualified Synaphe.Deterministic as D
import qualified Synaphe.Runtime as R
import Synaphe.Storage
import Synaphe.Storage.Memory
import Synaphe.Storage.Program
import StartSpec (race)
import StartDemo (right,orderInputs)
import StoragePrograms (fx)
import qualified StorageGolden
import qualified WorkerDemo

auth :: Authority
auth = Authority "law-tests"
epoch :: Epoch
epoch = Epoch 3
task :: S.Label
task = S.Label "task"
spec :: Spec Integer () Bool () String ()
spec = C.fixture

programs :: [Program]
programs = [Program spec,Program fx]
fresh :: IO Memory
fresh = newMemory auth epoch programs
req :: String -> Command a -> Request a
req = Request auth epoch . OpId
write :: Memory -> String -> Command a -> IO a
write m key command = do
  Applied answer <- submit (storage m) (req key command)
  pure answer
get :: Memory -> Query a -> IO a
get m q = do
  Right (Found value) <- observe (storage m) q
  pure value

check :: String -> Bool -> IO ()
check description ok = unless ok (fail description)

restart :: Memory -> IO Memory
restart m = do
  bytes <- freeze m >>= right
  Left Fenced <- discover (storage m) Nothing 1
  reopen auth epoch programs bytes >>= right

message :: Run -> String -> Envelope
message rid k = Envelope rid (Message "test" "client" k) (LiveSignal (S.Label "in")) (putEvent spec False)

-- Original P1 counterexample, on the compatibility API that exhibited it.
legacyTimer :: IO ()
legacyTimer = do
  directory <- R.newRegistry "timer" id (workflow spec)
  R.Created _ s <- R.startOrLoad directory 0 1 >>= right
  let local cmd = R.readView s >>= right . flip R.propose cmd >>= R.commit
  [(k,_)] <- D.ready . R.inspect <$> R.readView s
  [(10,first)] <- D.timers . R.inspect <$> R.readView s
  R.Saved (R.Receipt _ _ (Just x)) <- local (D.Claim k)
  [(10,claimed)] <- D.timers . R.inspect <$> R.readView s
  check "claim moved birth" (first == claimed && D.armedAt first == 0)
  lease <- R.acquire s (R.Worker "Alice") x 1 >>= right
  R.Recorded <- R.dispatch lease (const (pure R.Accepted))
  R.Saved _ <- local (D.Retry x)
  [(10,current)] <- D.timers . R.inspect <$> R.readView s
  check "activation reused" (current /= first && D.armedAt current == 3)
  R.Superseded <- R.readTimer s first
  R.TimerScheduled 10 <- R.readTimer s current
  True <- R.tick s 10
  R.Inactive <- R.driveUntil s 1 (R.Due first)
  R.Reached (Right _) <- R.driveUntil s 1 (R.Due current)
  R.Superseded <- R.readTimer s first
  v <- R.readView s
  replay <- right (D.restore (workflow spec) (R.journal v))
  check "timer replay drift" (D.snapshot replay == R.inspect v)

leaseAndArchive :: IO ()
leaseAndArchive = do
  m <- fresh
  Created rid <- write m "start" (StartOrLoad (identify spec 4))
  Right _ <- write m "pause" (Reserve rid task PauseFresh (Duration 2))
  Deferred <- write m "deferred" (Admit (message rid "later"))
  Right NotObserved <- observe (storage m) (MessageStatus (message rid "later"))
  Saved (Accepted (Turn _ _ _ (Just x))) <- write m "claim" (Local rid (Rev 0) (Claim task))
  Right old <- write m "lease" (Acquire rid x (Worker "Alice") (Duration 2))
  Right _ <- write m "begin" (Begin old)
  Unconfirmed <- write m "lost" (Finish old Unknown)
  a <- restart m
  Right () <- advanceTo a 2
  Right new@(Grant _ _ _ _ _ (Fence 2) _) <- write a "takeover" (Acquire rid x (Worker "Bob") (Duration 2))
  Right (Exposure _ (Rev 2) _ _) <- write a "again" (Begin new)
  LostAuthority <- write a "zombie" (Finish old Delivered)
  RecordedOutcome <- write a "delivered" (Finish new Delivered)
  Inserted _ <- write a "retry-mail" (Admit (message rid "later"))
  snapshot <- get a (ByRun rid)
  bytes <- freeze a >>= right
  Left Corrupt <- reopen auth epoch programs (BS.init bytes)
  Left Corrupt <- reopen auth epoch programs (BS.snoc bytes 1)
  Left Fenced <- reopen auth (Epoch 4) programs bytes
  Left Incompatible <- reopen auth epoch [] bytes
  let drifted = spec { putState = const (frame "state" True) }
  Left Corrupt <- reopen auth epoch [Program drifted] bytes
  b <- reopen auth epoch programs bytes >>= right
  check "lost host image" . (==snapshot) =<< get b (ByRun rid)
  Aborted Fenced <- submit (storage b) (Request auth (Epoch 2) (OpId "bad") (Finish new Unknown))
  bytes2 <- freeze b >>= right
  check "unstable roundtrip" (bytes == bytes2)
  putStrLn "Storage: takeover, stale completion, stable bytes, frame drift, unavailable definitions and invalid archives."

ownership :: IO ()
ownership = do
  (p,alias,_) <- orderInputs
  m <- fresh
  answers <- race [write m name (StartOrLoad (identify fx input)) | (input,name) <- [(p,"p"),(alias,"alias")]]
  check "partial resource ownership" (length [() | Owned <- answers] == 1 && length [() | Created _ <- answers] == 1)


reference :: C.Factory
reference a e ps use = newMemory a e ps >>= use . driver
  where
    driver m = C.Driver (storage m) (advanceTo m) (submitWith m . cut) $ do
      bytes <- freeze m >>= right
      Left Fenced <- discover (storage m) Nothing 1
      driver <$> (reopen a e ps bytes >>= right)
    cut C.BeforeCommit = LoseBefore
    cut C.AfterCommit = LoseAfter

tests :: IO ()
tests = StorageGolden.tests >> legacyTimer >> C.conformance reference >> leaseAndArchive >> ownership >> WorkerDemo.demo
