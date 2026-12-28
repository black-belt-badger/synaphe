module EngineRecoverySpec (spec) where

import Control.Concurrent (forkFinally, newEmptyMVar, putMVar, takeMVar)
import Control.Exception (throwIO)
import Control.Monad (forM, forM_, when, void)
import Data.IORef
import Data.List (intercalate, sort)
import qualified RecoverySpec as Q
import qualified Synaphe as S
import qualified Synaphe.Deterministic as D
import qualified Synaphe.Runtime as R
import System.Timeout (timeout)
import Test.Hspec

data Decision = Open | Approved deriving (Eq, Show)
data Result = Denied deriving (Eq, Show)

workflow :: S.Workflow () Decision Bool String String Result
workflow = S.Workflow (S.Definition "review" 1) begin step S.noSettlement (const repeatable)
  where
    repeatable = S.Policy S.MustResolve S.SameOperationKey
    begin _ () = Right (S.Await Open [S.Listen (S.Label "decision")])
    step _ Open (S.Signalled _ True) =
      Right (S.Await Approved [S.send (S.Label "publish") repeatable "draft-7/rev-1"])
    step _ Open (S.Signalled _ False) = Right (S.Complete Denied)
    step _ _ _ = Left "unexpected input"

checked :: Show e => Either e a -> IO a
checked = either (fail . show) pure

data Relay = Idle | Held (R.Lease String) | Waiting (R.Ack -> IO R.Outcome)
           | Reply (R.Ack -> IO R.Outcome) | Down

stage :: Relay -> String
stage Idle = "Idle"
stage Held{} = "Held"
stage Waiting{} = "Waiting"
stage Reply{} = "Reply"
stage Down = "Down"

runSchedule :: Q.Receiver -> [Q.Event] -> IO [String]
runSchedule receiver events = do
  let rid = D.RunId 7
      slot = D.EffectId rid (S.Label "decision")
      publish = D.EffectId rid (S.Label "publish")
      key = R.MessageKey "tenant" "reviewer" "decision"
  store <- R.openIsolated workflow rid 0 () >>= checked
  alice <- newIORef Idle
  bob <- newIORef Idle
  wire <- newIORef []
  ledger <- newIORef (0 :: Int, [])
  sends <- newIORef (0 :: Int)
  let relay Q.Alice = alice
      relay Q.Bob = bob
      resume answer = do
        admission <- R.admitSignal store key slot answer
        case admission of
          R.Fresh _ -> do
            R.Advanced _ (Right _) <- R.driveOne store
            pure ()
          R.Processed _ (Right _) -> pure ()
          R.KeyConflict -> pure ()
          other -> fail (show other)
      claim worker = do
        [(attempt,_)] <- R.outbox <$> R.readView store
        lease <- R.acquire store (R.Worker (show worker)) attempt 1 >>= checked
        writeIORef (relay worker) (Held lease)
      send worker = do
        Held lease <- readIORef (relay worker)
        packet <- newEmptyMVar
        ack <- newEmptyMVar
        finished <- newEmptyMVar
        void $ forkFinally (R.dispatch lease $ \delivery -> do
          putMVar packet (R.deliveryKey delivery, R.payload delivery)
          takeMVar ack) (putMVar finished)
        (effect, body) <- takeMVar packet
        effect `shouldBe` publish
        body `shouldBe` "draft-7/rev-1"
        modifyIORef' wire ((worker,(effect,body)):)
        modifyIORef' sends (+1)
        writeIORef (relay worker) (Waiting (\answer -> do
          putMVar ack answer
          takeMVar finished >>= either throwIO pure))
      crash worker = do
        state <- readIORef (relay worker)
        case state of
          Waiting finish -> finish R.Unknown `shouldReturn` R.Unconfirmed R.Unknown
          Reply finish -> finish R.Unknown `shouldReturn` R.Unconfirmed R.Unknown
          Held _ -> pure ()
          _ -> fail "no live worker to interrupt"
        R.tick store 1 `shouldReturn` True
        writeIORef (relay worker) Down
      deliver worker = do
        messages <- readIORef wire
        Just operation <- pure (lookup worker messages)
        writeIORef wire (filter ((/= worker) . fst) messages)
        atomicModifyIORef' ledger $ \(n,keys) ->
          let known = receiver == Q.Keyed && operation `elem` keys
              updated = if receiver == Q.Keyed then [operation] else []
          in ((if known then n else n+1, updated), ())
        state <- readIORef (relay worker)
        case state of
          Waiting finish -> writeIORef (relay worker) (Reply finish)
          Down -> pure ()
          _ -> fail "unexpected delivery"
      apply event = case event of
        Q.Approve -> resume True
        Q.Deny -> resume False
        Q.Commit -> do
          view <- R.readView store
          candidate <- checked (R.propose view (D.Claim publish))
          competing <- checked (R.propose view (D.Claim publish))
          R.Saved _ <- R.commit candidate
          R.Reload <- R.commit competing
          pure ()
        Q.Claim worker -> claim worker
        Q.Send worker -> send worker
        Q.Deliver worker -> deliver worker
        Q.Crash worker -> crash worker
        Q.Finish worker -> do
          Reply finish <- readIORef (relay worker)
          finish R.Accepted `shouldReturn` R.Recorded
          writeIORef (relay worker) Idle
      observe = do
        view <- R.readView store
        decision <- case D.status (R.inspect view) of
          D.Waiting value -> pure (show value)
          D.Finished Denied -> pure "Denied"
          other -> fail (show other)
        row <- case R.outbox view of
          [] -> pure "Absent"
          [(_, R.Delivered)] -> pure "Done"
          [_] -> pure "Pending"
          _ -> fail "multiple outbox rows"
        stages <- mapM (fmap stage . readIORef) [alice,bob]
        workers <- sort . map (show . fst) <$> readIORef wire
        count <- readIORef sends
        (writes, receipts) <- readIORef ledger
        pure $ intercalate "\t" ([decision,row] ++ stages ++
          [if null workers then "-" else intercalate "," workers, show count, show writes,
           if null receipts then "-" else "run-7/publish/draft-7/rev-1"])
  first <- observe
  rest <- forM events $ \event -> apply event >> observe
  pure (first:rest)

spec :: Spec
spec = describe "Public runtime against Quint" $
  forM_ Q.schedules $ \(name, receiver, events, _) -> it name $ do
    expected <- drop 1 . lines <$> readFile ("verification/quint/fixtures/" ++ name ++ ".tsv")
    timeout 10000000 (runSchedule receiver events) `shouldReturn` Just expected
    when (name == "Keyed") $ do
      broken <- timeout 10000000 (runSchedule Q.Plain events)
      case broken of
        Just rows -> do
          plain <- drop 1 . lines <$> readFile "verification/quint/fixtures/Plain.tsv"
          rows `shouldBe` plain
          rows `shouldNotBe` expected
        Nothing -> expectationFailure "negative control timed out"
