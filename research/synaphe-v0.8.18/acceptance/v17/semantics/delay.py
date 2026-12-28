"""Change only clock advancement, extra worker slice and evidence checks in the test fixture."""
from pathlib import Path
src=Path(__file__).parent/".build/.build/15/BranchDemo.hs"
text=src.read_text()
def change(old,new):
    global text
    assert text.count(old)==1,old
    text=text.replace(old,new)
change("[_,mode] <- getArgs","[tick,mode] <- getArgs")
change("if null prior then pure Unknown else respond",'if null prior then pure Unknown else mark "ReplyClock" >> respond')
change('  mark "AcceptedTurns"', '''  if tick=="8" then pure () else do
    W.Slice extra _ True Nothing <- W.runSlice pump (W.Budget 8 5000000)
    Just (W.Published (Saved (Accepted _))) <- pure (lookup aiRun extra)
    pure ()
  mark "AcceptedTurns"''')
change("length saved==41","length saved==(if tick==\"8\" then 41 else 42)")
change('"41 resolved intents"', 'show (length saved),"resolved intents"')
change("  Just (W.Dispatched _ Delivered RecordedOutcome) <- pure (lookup fxRun found)",'''  Just (W.Dispatched _ Delivered outcome) <- pure (lookup fxRun found)
  unless (outcome==(if tick=="10" then LostAuthority else RecordedOutcome)) (fail "finish status")
  putStrLn ("PASS FX second finish "++show outcome)''')
src.write_text(text)
