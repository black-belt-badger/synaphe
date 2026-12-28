-- Every phase is run by a separate process. Only archived data crosses
-- the boundary. The receiver fixtures own separate files.
module StorageDemo (phase) where

import Control.Exception (Exception,try,throwIO)
import Control.Monad (unless)
import qualified Data.Binary as Bin
import qualified Data.ByteString as BS
import qualified Approval as A
import qualified Budget as B
import qualified FX as F
import qualified Publisher as Pub
import qualified Saga as S
import qualified Simulator as Ref
import StartDemo (orderInputs,right)
import StoragePrograms
import Synaphe (Policy(..),EndRule(..),Repeat(..))
import Synaphe.Storage
import Synaphe.Storage.Memory
import Synaphe.Storage.Program

data ResponseLost = ResponseLost deriving Show
instance Exception ResponseLost

authority :: Authority
authority = Authority "bookshop-and-press"
epoch :: Epoch
epoch = Epoch 1

request :: String -> Command a -> Request a
request name = Request authority epoch (OpId name)

apply :: Memory -> String -> Command a -> IO a
apply m name cmd = do
  reply <- submit (storage m) (request name cmd)
  case reply of
    Applied value -> pure value
    Aborted err -> fail (name ++ " failed " ++ show err)
    _ -> fail (name ++ " did not apply exactly once")

view :: Memory -> Run -> IO Image
view mem rid = do
  Right (Found v) <- observe (storage mem) (ByRun rid)
  pure v

plan :: Memory -> Run -> IO Plan
plan mem rid = do
  Right (Found (Just p)) <- observe (storage mem) (NextPlan rid)
  pure p

consume :: Memory -> String -> Run -> IO Resolution
consume mem name rid = do
  p <- plan mem rid
  Saved r <- apply mem name (Publish p)
  pure r

-- Bounded worker reads. Only the freshly committed Begin supplies the body.
claim :: Memory -> String -> Run -> IO Grant
claim m name rid = do
  Right (Found (ClaimEffect rev k)) <- observe (storage m) (NextWork rid)
  Saved (Accepted (Turn _ _ _ (Just x))) <- apply m (name ++ "/claim") (Local rid rev (Claim k))
  Right (Found (LeaseAttempt selected)) <- observe (storage m) (NextWork rid)
  unless (selected == x) (fail "wrong attempt selected")
  Right g <- apply m (name ++ "/lease") (Acquire rid x (Worker "Alice") (Duration 2))
  pure g

deliver :: Memory -> String -> Run -> Message -> (Frame -> IO Frame) -> IO ()
deliver m name rid msg receiver = do
  g <- claim m name rid
  Sent Delivered (Applied RecordedOutcome) <- dispatchOnce (storage m) authority epoch
    (OpId (name ++ "/begin")) (OpId (name ++ "/ack")) g $ \delivery -> do
      let OperationKey _ _ k = dispatchKey delivery
      evidence <- receiver (dispatchAction delivery)
      Inserted _ <- apply m (name ++ "/admit") (Admit (Envelope rid msg (Reply k) evidence))
      pure Delivered
  pure ()

decision :: Run -> A.Reviewer -> Envelope
decision rid who = Envelope rid (Message "press" "dashboard" (if who == A.Owner then "7" else "guest"))
  (LiveSignal A.decisionSlot) (putEvent ai (A.Approved who A.example))

budget :: FilePath -> Frame -> IO Frame
budget path body = do
  S.Change command <- right (readAction body)
  original <- Bin.decodeFile path >>= right . loadBudget
  (updated,reply) <- right (B.apply (B.version original) command original)
  Bin.encodeFile path (budgetData updated)
  pure (putEvent fx (S.BudgetReply reply))

save :: FilePath -> Memory -> IO ()
save path m = do
  bytes <- freeze m >>= right
  BS.writeFile path bytes
  Left Fenced <- discover (storage m) Nothing 1
  pure ()

load :: FilePath -> IO Memory
load path = BS.readFile path >>= reopen authority epoch programs >>= right

-- Find both runs without any saved handles.
locate :: Memory -> IO (Run,Run)
locate m = do
  (p,_,_) <- orderInputs
  let original@(Start key fmt _ _) = identify ai A.draft
  Right (Found (aiRun,pinned)) <- observe (storage m) (Locate key)
  Right (Found exact) <- observe (storage m) (Business original)
  unless (pinned == fmt && exact == aiRun) (fail "wrong pinned publication")
  Right (Found fxRun) <- observe (storage m) (Business (identify fx p))
  pure (aiRun,fxRun)

prepare :: FilePath -> IO ()
prepare dir = do
  m <- newMemory authority epoch programs
  Created aiRun <- apply m "editor" (StartOrLoad (identify ai A.draft))
  deliver m "model" aiRun (Message "press" "model" "7") (const (pure (putEvent ai A.fakeModel)))
  Accepted _ <- consume m "model/turn" aiRun
  Inserted _ <- apply m "guest" (Admit (decision aiRun A.Guest))
  Rejected _ <- consume m "guest/turn" aiRun
  Right () <- advanceTo m 4
  InDoubt _ <- submitWith m LoseAfter (request "approval" (Admit (decision aiRun A.Owner)))
  Right () <- advanceTo m 5
  (p,alias,_) <- orderInputs
  Created fxRun <- apply m "purchase" (StartOrLoad (identify fx p))
  Owned <- apply m "alias" (StartOrLoad (identify fx alias))
  initialBudget <- right (B.open 200000)
  Bin.encodeFile (dir ++ "/budget.bin") (budgetData initialBudget)
  deliver m "reserve" fxRun (Message "shop" "budget" "reserve") (budget (dir ++ "/budget.bin"))
  Accepted _ <- consume m "reserve/turn" fxRun
  Right () <- advanceTo m 6
  ((_,bank),_,_) <- right (Ref.prepare Ref.Printer)
  deliver m "trade" fxRun (Message "shop" "bank-B" "exec-7") $ \body -> do
    S.Submit order <- right (readAction body)
    (_,report@(F.Filled _ _)) <- right (F.execute (F.Tick 6) order bank)
    pure (putEvent fx (S.BankReply report))
  pFill <- plan m fxRun
  InDoubt _ <- submitWith m LoseAfter (request "fill" (Publish pFill))
  Image { workflowRev = Rev 6, relay = [], ready = [(_,action)] } <- view m fxRun
  S.Change (B.Book _) <- right (readAction action)
  save (dir ++ "/first.bin") m
  putStrLn "1  Stopped at tick 6. Approval admitted at 4. FX fill committed at revision 6, booking unclaimed."

resume :: FilePath -> IO ()
resume dir = do
  m <- load (dir ++ "/first.bin")
  (aiRun,fxRun) <- locate m
  (_,alias,_) <- orderInputs
  Owned <- apply m "alias-again" (StartOrLoad (identify fx alias))
  Right (Found (Resolved _ (Rejected _))) <- observe (storage m) (MessageStatus (decision aiRun A.Guest))
  Right (Found (Pending (Position 4 _))) <- observe (storage m) (MessageStatus (decision aiRun A.Owner))
  Replayed (Inserted (Position 4 _)) <- submit (storage m) (request "approval" (Admit (decision aiRun A.Owner)))
  Right (Page hints _ _) <- discover (storage m) Nothing 10
  unless (Hint fxRun [Unclaimed] `elem` hints && Hint aiRun [Inbox] `elem` hints)
    (fail ("missing discovered work " ++ show hints))
  deliver m "book" fxRun (Message "shop" "budget" "book") (budget (dir ++ "/budget.bin"))
  Accepted (Turn (Rev 9) _ _ _) <- consume m "book/turn" fxRun
  Accepted (Turn _ 4 _ _) <- consume m "approval/turn" aiRun
  grant <- claim m "tool" aiRun
  -- The receiver persisted its proof, then the relay disappeared before Finish.
  lost <- try (dispatchOnce (storage m) authority epoch (OpId "tool/begin") (OpId "tool/ack") grant $ \delivery -> do
    auth <- right (readTool (dispatchAction delivery))
    unless (A.issuedAt auth == 4 && A.validUntil auth == 9) (fail "authorization drift")
    (ledger,proof) <- right (Pub.publish 6 auth Pub.empty)
    Bin.encodeFile (dir ++ "/publisher.bin") (Pub.writes ledger,putEvent ai (A.Reported proof))
    throwIO ResponseLost)
  case lost of
    Left ResponseLost -> pure ()
    _ -> fail "unexpected callback result"
  save (dir ++ "/second.bin") m
  putStrLn "2  Rebuilt both runs. Booked once. Publisher wrote once, then its relay lost the response."

verify :: FilePath -> IO ()
verify dir = do
  m <- load (dir ++ "/second.bin")
  (aiRun,fxRun) <- locate m
  Right () <- advanceTo m 8
  Image { relay = [Job x@(Attempt k _) _ _ _ _ (Sending g)],
          obligations = [Obligation _ (Policy MustResolve NoRepeat)] } <- view m aiRun
  NoSend (Replayed (Right _)) <- dispatchOnce (storage m) authority epoch (OpId "tool/begin")
    (OpId "tool/ack") g (const (fail "replay invoked publisher"))
  Left NeedsReview <- apply m "review" (Acquire aiRun x (Worker "Bob") (Duration 2))
  (count,proof) <- Bin.decodeFile (dir ++ "/publisher.bin") :: IO (Int,Frame)
  unless (count == 1) (fail "duplicate publication")
  Inserted _ <- apply m "proof" (Admit (Envelope aiRun (Message "press" "publisher" "42") (Reply k) proof))
  Accepted _ <- consume m "proof/turn" aiRun
  Image { status = Completed aiResult, obligations = [], relay = [] } <- view m aiRun
  Image { status = Completed fxResult, workflowRev = Rev 9, relay = [], mailbox = rows } <- view m fxRun
  [Accepted (Turn (Rev 6) _ _ _)] <- pure [r | (Envelope _ (Message _ "bank-B" "exec-7") _ _,Resolved _ r) <- rows]
  actual <- Bin.decodeFile (dir ++ "/budget.bin") >>= right . loadBudget
  unless (aiResult == putResult ai A.Done && fxResult == putResult fx S.Purchased &&
          B.spent actual == 110300 && B.version actual == 2) (fail "wrong business outcome")
  bytes <- freeze m >>= right
  restored <- reopen authority epoch programs bytes >>= right
  bytes' <- freeze restored >>= right
  unless (bytes == bytes') (fail "unstable archive")
  putStrLn "3  Recovered publisher proof without resend. AI Done, FX Purchased, 110300 cents spent. Original fill receipt still reports revision 6."

phase :: String -> FilePath -> IO ()
phase "prepare" = prepare
phase "resume" = resume
phase "verify" = verify
phase _ = const (fail "choose prepare, resume or verify")
