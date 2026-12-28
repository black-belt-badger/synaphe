module Main (main) where

import qualified Approval as A
import qualified StorageDemo
import qualified WorkerDemo
import System.Environment (getArgs)
import qualified InboxDemo
import qualified BusyDemo
import qualified Publisher as Pub
import qualified Refusal
import qualified Zombie
import qualified StartDemo
import qualified Cancellation
import qualified ApprovalDemo
import Bookshop
import Boundary (claimRace)
import qualified Budget as B
import Control.Monad (forM_)
import Harness
import Review
import qualified Saga as S
import qualified Simulator as Ref
import Synaphe.Deterministic

main :: IO ()
main = do
  args <- getArgs
  case args of
    ["worker"] -> WorkerDemo.demo
    ["recovery",stage,dir] -> StorageDemo.phase stage dir
    [] -> demos
    _ -> fail "usage: synaphe-demo [worker | recovery prepare|resume|verify DIR]"

demos :: IO ()
demos = do
  BusyDemo.demo
  InboxDemo.demo
  ApprovalDemo.demo
  Cancellation.demo
  StartDemo.demo
  Refusal.demo
  Zombie.demo
  putStrLn "Bookshop / $2,000 / Alice first / amounts in USD cents"
  forM_ [minBound..maxBound] $ \mode -> do
    out <- either fail pure (play 200000 Ref.Printer mode)
    putStrLn (show mode ++ "  " ++ show (firstPhase out,secondPhase out)
      ++ "  available " ++ show (B.available (balance out))
      ++ "  spent " ++ show (B.spent (balance out)) ++ "  trades " ++ show (trades out))
  putStrLn "Same reservation at tick 5, two dispatch schedules"
  (_, (s,_),_) <- either fail pure (Ref.prepare Ref.Printer)
  initial <- either fail pure (beginPurchase (RunId 31) s)
  (reservation,_,sent) <- either fail pure (dispatch 5 initial)
  held <- either fail pure (respond 5 reservation (S.BudgetReply (B.Receipt (S.hold s) (S.cost s) B.Held)) sent)
  unsent <- either fail pure (fireNext held)
  (_,_,claimed) <- either fail pure (dispatch 6 held)
  silent <- either fail pure (fireNext claimed)
  putStrLn ("No claim, tick 7  " ++ show (map snd (ready (snapshot unsent))))
  putStrLn ("Started at 6, tick 9  " ++ show (map snd (ready (snapshot silent))))
  putStrLn "Tool approval / decide before 6, execute before 10"
  expired <- either fail pure deadlineFirst
  putStrLn ("No decision by 6  " ++ show (status (snapshot expired)))
  (tool,running) <- either fail pure approved
  putStrLn ("Approved at 5, dispatched at 6, reply missing  " ++ show (status (snapshot running))
    ++ "  " ++ show (inFlight (snapshot running)))
  grant <- either fail pure (toolGrant running)
  (_,proof) <- either (fail . show) pure (Pub.publish 7 grant Pub.empty)
  done <- either fail pure (respond 7 tool (A.Reported proof) running)
  putStrLn ("After confirmation  " ++ show (status (snapshot done)))
  review <- either fail pure (fireNext running)
  putStrLn ("Without confirmation, tick 9  " ++ show (status (snapshot review)))
  (offers,keys,winners) <- either fail pure claimRace
  putStrLn ("Two simulated workers: " ++ show offers ++ " proposals, " ++ show keys
    ++ " distinct attempt key, " ++ show winners ++ " winner with an ideal atomic version check.")
