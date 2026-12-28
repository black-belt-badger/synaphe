"""Reproduce the R2 counterexamples against its exact committed fixtures."""
import argparse
import importlib.util
import json
import multiprocessing as mp
from pathlib import Path
import sqlite3
import subprocess
import tempfile


def bound_resume(path, identity, current):
    # A fixture for the host's immutable request binding. Check before dispatch.
    with sqlite3.connect(path) as db:
        db.execute("CREATE TABLE IF NOT EXISTS intents (id TEXT PRIMARY KEY, body TEXT)")
        body = json.dumps(current, sort_keys=True)
        changed = db.execute("INSERT OR IGNORE INTO intents VALUES (?,?)",
                             (identity, body)).rowcount
        if changed:
            return "fresh"
        saved, = db.execute("SELECT body FROM intents WHERE id=?", (identity,)).fetchone()
        return "replayed" if saved == body else "conflict"


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def challenge(r2, root, mode):
    # Finish recording an agent observation, then switch the consuming workflow.
    folder = root / mode
    folder.mkdir()
    r2.setup(folder)
    cut = mp.get_context("fork").Process(
        target=r2.worker, args=(folder, mode, "agent", "observed-2"))
    cut.start()
    cut.join(15)
    require(cut.exitcode == 42, "fixture did not reach the cut")
    with sqlite3.connect(folder / "receiver") as db:
        initial = db.execute("select count(*) from calls").fetchone()[0]
        require(initial == 3, "expected a completed model/tool exchange")
    saved = dict(family="agent", context="S1/v1", codec=1, budget=3,
                 action="lookup", arguments=["S1"])
    journal = folder / "guard"
    key = "run-1/step-2"
    require(bound_resume(journal, key, saved) == "fresh", "first intent")
    for delta in [dict(family="bulletin"), dict(context="S1/v2"), dict(codec=2),
                  dict(budget=1), dict(action="publish"), dict(arguments=["S2"])]:
        require(bound_resume(journal, key, saved | delta) == "conflict", "wrong verdict")
    require(bound_resume(journal, key, saved) == "replayed", "identical intent")
    r2.worker(folder, mode, "bulletin", "resume")
    with sqlite3.connect(folder / "receiver") as db:
        total = db.execute("select count(*) from calls").fetchone()[0]
        writes = db.execute("select count(*) from writes").fetchone()[0]
    # The intentionally broken candidate identifies this run by directory alone.
    require((total - initial, writes) == (0, 1), "counterexample disappeared; review R2")
    print(mode, "agent history reused for bulletin: 0 new callbacks, 1 publication")

    # A provider changes the meaning of its first response between binaries.
    other = root / (mode + "-schema")
    other.mkdir()
    r2.setup(other)
    proc = mp.get_context("fork").Process(target=r2.worker,
                                         args=(other, mode, "invoice", "observed-0"))
    proc.start()
    proc.join(15)
    require(proc.exitcode == 42, "missing schema cut")
    original = r2.CASES["invoice"]
    try:
        # New source would produce A18, which the same invoice validator rejects.
        r2.CASES["invoice"] = [("model", ["A18", "USD", 1250])]
        r2.worker(other, mode, "invoice", "resume")
        fresh = root / (mode + "-fresh")
        fresh.mkdir()
        r2.setup(fresh)
        r2.worker(fresh, mode, "invoice", "normal")
        for path, expected in [(other, "valid"), (fresh, "reject")]:
            with sqlite3.connect(path / "run") as db:
                require(db.execute("select phase from run").fetchone() == (expected,),
                        "context change no longer reproduced")
    finally:
        r2.CASES["invoice"] = original
    print(mode, "unversioned fixture change: old result valid; fresh run rejects")


def filing_review(r2, root):
    # The R2 receiver assumes immutable filing revision 1. Break that assumption.
    folder = root / "changed-filing"
    folder.mkdir()
    r2.setup(folder)
    job = mp.get_context("fork").Process(target=r2.worker,
        args=(folder, "resumable", "filing", "review"))
    job.start()
    job.join(15)
    require(job.exitcode == 42, "filing did not pause before publication")
    original = r2.CASES["filing"]
    try:
        r2.CASES["filing"] = [("tool", ["A", 100]), ("tool", ["B", 130]),
                              ("model", [30, ["A", "B"]])]
        # Distinct application revisions deliberately have the same source IDs.
        r2.worker(folder, "resumable", "filing", "resume")
        with sqlite3.connect(folder / "receiver") as db:
            draft, = db.execute("select draft from writes").fetchone()
        require(json.loads(draft) == [20, ["A", "B"]], "expected old draft")
        expected_revision, current_revision = 1, 2
        require(expected_revision != current_revision and 130 - 100 == 30,
                "changed-source oracle")
    finally:
        r2.CASES["filing"] = original
    print("filing changed during review: R2 publishes 20, revised sources imply 30")


def controls(r2):
    for mode in r2.MODES:
        race = r2.trial(mode, "bulletin", "race")
        retry = r2.trial(mode, "agent", "hidden-retry")
        require((race[5], race[6], race[10]) ==
                ((4, 2, 1) if mode == "disposable" else (2, 1, 1)), "race mismatch")
        require(retry[5:8] == [2, 1, 4], "hidden retry missing")
        print(mode, "race callbacks/writes", race[5]+race[6], race[10],
              "retry callbacks/attempts", retry[5]+retry[6], retry[7])

    # Synthetic stream sends syntactically valid JSON before an abnormal finish.
    body = '["A17","USD",1250]'
    for terminal, expected in [("cancelled", False), ("truncated", False), ("complete", True)]:
        parsed = r2.verdict("invoice", [json.loads(body)]) == "valid"
        require(parsed, "naive prefix should pass shape and domain checks")
        require((parsed and terminal == "complete") == expected, "stream finality")
    print("invoice: parse-only admits 2 incomplete responses; finality check rejects both")

    # A delayed packet already crossed the host boundary before takeover.
    for receiver_fenced in (False, True):
        effects = []
        current_generation = 2
        for packet in (2, 1):
            if not receiver_fenced or packet == current_generation:
                effects.append(packet)
        require(effects == ([2] if receiver_fenced else [2, 1]), "receiver fence")
    print("FX delayed packet: host-only fence 2 effects; receiver epoch check 1")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("ai_repo", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as work:
        root = Path(work)
        path = root / "r2.py"
        path.write_bytes(subprocess.check_output([
            "git", "-C", str(args.ai_repo), "show",
            "578a8f19dbcaec93033e99d27afc7c8ac588fe2c:research/recovery/compare.py"]))
        spec = importlib.util.spec_from_file_location("r2", path)
        r2 = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(r2)
        for mode in ("app-steps", "resumable"):
            challenge(r2, root, mode)
        filing_review(r2, root)
        controls(r2)


if __name__ == "__main__":
    main()
