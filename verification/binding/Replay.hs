{-# LANGUAGE GADTs #-}
module Replay (check, owner, era, programs) where

import Control.Monad (foldM, unless)
import Data.IORef
import Data.List (intercalate)
import qualified Synaphe as S
import Synaphe.Storage
import Synaphe.Storage.Program
import qualified Synaphe.Worker as W

-- The application supplies canonical immutable input. In particular "family"
-- is inside the binding at this occupied slot, not a way to allocate a new slot.
type Intent = [(String,String)]

original :: Intent
original = zip ["family","context","codec","budget","action","arguments"]
               ["agent","v1","json-v1","3","invoice","A17"]

intent :: String -> Intent
intent change = [(k, if k == change then v ++ "-changed" else v) | (k,v) <- original]

model, publication :: S.Label
model = S.Label "model"
publication = S.Label "publish"

spec :: Spec Intent () String String String ()
spec = Spec wf identifyInput (unframe "intent") (unframe "reply") (frame "reply")
            (frame "state") (frame "action") (frame "error") (frame "result")
  where
    identifyInput i = Start (StartKey "tenant" "directory" (frame "ordinal" (1 :: Int)))
                            (formatOf spec) (frame "intent" i) []
    policy = S.Policy S.MustResolve S.NoRepeat
    wf = S.Workflow (S.Definition "bound-request" 1)
      (\_ _ -> Right (S.Await () [S.send model policy "invoice"]))
      react S.noSettlement (const policy)
    react _ () (S.Answer label "invoice" answer) | label == model =
      Right (S.Await () [S.send publication policy answer])
    react _ () _ = Left "unexpected reply"

owner :: Authority
owner = Authority "bound-request"
era :: Epoch
era = Epoch 1
programs :: [Program]
programs = [Program spec]

type Row = (String, Int, Int, Bool)

render :: String -> Row -> String
render op (reply,models,writes,pending) = intercalate "\t"
  [op,reply,show models,show writes,if pending then "true" else "false"]

-- Independent application ledger. Reopening retains its entries. A lookup
-- has no transition that can call a provider or consume pending publication.
reference :: [String] -> [String]
reference = go [] 0 0 False
  where
    go _ _ _ _ [] = []
    go ledger calls writes pending (op:rest) =
      let (next,c,w,p,answer) = case op of
            "record" -> ([(original,"A17")],calls+1,writes,True,"A17")
            "publish" | pending -> (ledger,calls,writes+1,False,"-")
            "init" -> (ledger,calls,writes,pending,"-")
            "reopen" -> (ledger,calls,writes,pending,"-")
            _ -> (ledger,calls,writes,pending,maybe "conflict" id (lookup (intent op) ledger))
      in render op (answer,c,w,p) : go next c w p rest

check :: FilePath -> IO (Storage IO) -> IO (Storage IO) -> IO ()
check fixture open reopen = do
  expected <- lines <$> readFile fixture
  let ops = map (takeWhile (/= '\t')) expected
  unless (reference ops == expected && not (null expected)) (fail "independent ledger differs")
  calls <- newIORef (0 :: Int)
  writes <- newIORef ([] :: [String])
  lastBegin <- newIORef Nothing
  ids <- newIORef (0 :: Int)
  db <- open
  let req = Request owner era . OpId
      start i = req "occupied-ordinal" (StartOrLoad (identify spec i))
      image port rid = do
        Right (Found value) <- observe port (ByRun rid)
        pure value
      historical port rid = do
        saved <- image port rid
        case [body | (Envelope _ _ (Reply k) body, Resolved _ (Accepted _)) <- mailbox saved, k == model] of
          [body] -> either (fail . show) pure (unframe "reply" body)
          _ -> fail "missing recorded response"
      runWorker port rid label = do
        let send info = do
              unless (dispatchKey info == OperationKey owner rid label) (fail "unexpected receiver")
              Right body <- pure (unframe "action" (dispatchAction info))
              if label == model then do
                unless (body == "invoice") (fail "model input differs")
                n <- atomicModifyIORef' calls (\x -> (x+1,x))
                let answer = if n == 0 then "A17" else "A18"
                    envelope = Envelope rid (Message "tenant" "model" "answer")
                                 (Reply model) (putEvent spec answer)
                Applied (Inserted _) <- submit port (req "reply" (Admit envelope))
                pure Delivered
              else modifyIORef' writes (++ [body]) >> pure Delivered
            remember saved = W.withRequest saved $ \(Request _ _ op cmd) -> case cmd of
              Begin grant -> writeIORef lastBegin (Just (op,grant))
              _ -> pure ()
            host = W.Host (pure . W.ReceiverCurrent) port owner era (Worker "one") (Duration 4)
              (atomicModifyIORef' ids (\n -> (n+1,OpId ("worker-" ++ show n))))
              remember (const (pure W.DrainFirst)) id send
        W.Published (Saved (Accepted _)) <- W.serviceOne host rid
        W.Dispatched _ Delivered RecordedOutcome <- W.serviceOne host rid
        pure host
      step (old,known) (op,line) = do
        port <- if op == "reopen" then reopen else pure old
        (active,answer) <- case (op,known) of
          ("init",Nothing) -> pure (Nothing,"-")
          ("record",Nothing) -> do
            Applied (Created rid) <- submit port (start original)
            host <- runWorker port rid model
            W.Published (Saved (Accepted _)) <- W.serviceOne host rid
            value <- historical port rid
            pure (Just rid,value)
          ("reopen",_) -> pure (known,"-")
          ("publish",Just rid) -> runWorker port rid publication >> pure (known,"-")
          (_,Just rid) -> do
            let command = start (intent op)
            receipt <- submit port command
            evidence <- observe port (Outcome command)
            business <- observe port (Business (identify spec (intent op)))
            case (receipt,evidence,business) of
              (Replayed (Created prior),Right (Found (Created same)),Right (Found target))
                | prior == rid && same == rid && target == rid -> do
                Just (beginId,grant) <- readIORef lastBegin
                NoSend (Replayed (Right _)) <- dispatchOnce port owner era beginId
                  (OpId "unused-finish") grant (const (fail "historical Begin entered receiver"))
                value <- historical port prior
                pure (known,value)
              (BindingConflict,Right DifferentBinding,Right DifferentBinding) -> pure (known,"conflict")
              _ -> fail ("unexpected start receipt at " ++ op)
          _ -> fail ("invalid schedule at " ++ op)
        pending <- case active of
          Nothing -> pure False
          Just rid -> any ((== publication) . fst) . ready <$> image port rid
        models <- readIORef calls
        effects <- readIORef writes
        let actual = render op (answer,models,length effects,pending)
        unless (all (== "A17") effects && actual == line)
          (fail ("expected " ++ line ++ ", observed " ++ actual ++ ", writes " ++ show effects))
        pure (port,active)
  _ <- foldM step (db,Nothing) (zip ops expected)
  putStrLn ("Matched " ++ show (length expected) ++ " binding states.")
