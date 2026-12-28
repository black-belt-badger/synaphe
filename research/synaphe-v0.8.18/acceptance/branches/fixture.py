"""Build a test-only receiver variant, using supplied workflow code verbatim."""
from pathlib import Path
import sys

lab = Path(__file__).resolve().parent
src = Path(sys.argv[1])
s = (src / "examples/WorkerDemo.hs").read_text()
def change(old, new):
    global s
    if s.count(old) != 1:
        raise ValueError(old)
    s = s.replace(old,new)

change("module WorkerDemo", "module BranchDemo")
change("import Data.IORef", "import Data.IORef\nimport System.Environment (getArgs)")
change("  budget <- right", """  [_,mode] <- getArgs
  let release = mode `elem` ["release","both"]
      refuse = mode `elem` ["refuse","both"]
  budget <- right""")
change("(P.publish 6 grant old)", "(P.publish (if refuse then 9 else 6) grant old)")
change("                case cmd of\n                  B.Book _ -> do", """                case cmd of
                  B.Reserve _ _ -> respond
                  _ -> do""")
change("                  _ -> respond\n", "")
change("                (_,report@(F.Filled _ _)) <- right (F.execute (F.Tick 6) order bank)", """                let F.Order _ (F.Quote _ _ _ expiry) = order
                (_,report) <- right (F.execute (if release then expiry else F.Tick 6) order bank)
                unless (case report of F.Rejected{} -> release; F.Filled{} -> not release) (fail "bank outcome")""")
change("  1 <- P.writes <$> readIORef ledger","  writes <- P.writes <$> readIORef ledger")
change("B.spent actual==110300", "B.spent actual==(if release then 0 else 110300) && writes==(if refuse then 0 else 1)")
change("putResult ai A.Done", "putResult ai (if refuse then A.ExecutionExcluded else A.Done)")
change("putResult fx S.Purchased","putResult fx (if release then S.Returned else S.Purchased)")
change('  putStrLn ("Worker FX Purchased, one order, two booking calls, one charge of 110300 cents. AI Done, one publication, no resend. Recovered "++show (length saved)++" intents.")', '''  unless (length saved==41) (fail "receipt count")
  putStrLn (unwords ["PASS worker",mode,"FX",if release then "Returned" else "Purchased",
            "one order, two same-key finish calls, budget v2 spend",show (B.spent actual),
            "AI",if refuse then "ExecutionExcluded" else "Done","one tool dispatch, publications",
            show writes,"41 resolved intents"])''')
(lab/".build"/sys.argv[2]/"BranchDemo.hs").write_text(s)
