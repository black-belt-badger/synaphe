"""Audit the recorded cross-registration comparison matrix."""
from pathlib import Path
import sys

if not __debug__:
    raise RuntimeError("Enable assertions")
path=Path(sys.argv[1]) if len(sys.argv)>1 else Path(__file__).with_name("raw.log")
blocks=path.read_text().split("\nCASE ")[1:]
assert len(blocks)==12
for block,(tick,mode) in zip(blocks,[(t,m) for t in (8,9,10) for m in ("normal","refuse","release","both")]):
    key,*lines=block.splitlines()
    assert key==f"{tick} {mode}"
    assert "PASS CUT 34 both variants agree vs fixed replay at samples 8,9,10" in lines
    assert "PASS FX second finish "+("LostAuthority" if tick==10 else "RecordedOutcome") in lines
    matches=[line for line in lines if line.startswith("PASS PRE ")]
    assert len(matches)==(2 if tick==8 else 3)
    if tick==8:
        assert "PASS all six baseline cuts 34..39, both variants agree at samples 8..10" in lines
        assert matches[0].startswith("PASS PRE AI cut 39 Mail")
    else:
        assert matches[0].startswith("PASS PRE AI cut 39 Due") and '9 both self-checks' in matches[0]
        assert matches[2].startswith("PASS PRE AI cut 41 Mail")
    assert matches[0].endswith("False")
    assert matches[1].startswith("PASS PRE FX cut 40 Mail")
    for line in matches:
        assert "both self-checks matched, projections equal," in line
        if "Mail" in line:
            assert f"Position {tick} " in line and line.endswith(str(tick>8))
    purchased=mode in ("normal","refuse")
    published=mode in ("normal","release")
    count=41 if tick==8 else 42
    assert (f"PASS worker {mode} FX {'Purchased' if purchased else 'Returned'} one order, "
            f"two same-key finish calls, budget v2 spend {110300 if purchased else 0} AI "
            f"{'Done' if published else 'ExecutionExcluded'} one tool dispatch, publications "
            f"{int(published)} {count} resolved intents") in lines
    assert f"PASS FINAL reference replay and receipt count {count}" in lines
    assert lines[-1]=="PASS identical ordered receipt rows through immediate PostgreSQL restart"
print("PASS 12 worker histories, 32 pre-publication comparisons, 16 detected changes, 12 receipt restarts")
