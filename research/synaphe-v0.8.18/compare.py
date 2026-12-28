"""Cross-check selected observable outcomes against the saved Quint test traces."""
from pathlib import Path
import json
import subprocess
import sys

here = Path(__file__).resolve().parent
traces = here.parent / "synaphe-quint" / "traces"
log = (Path(sys.argv[1]).read_text() if len(sys.argv) > 1 else
       subprocess.check_output(["bash", "check.sh"], cwd=here, text=True))
for name, suffix in [("ObserveFirst", "Observe"), ("RefuseFirst", "First"),
                     ("PublishFirst", "PublishFirst"), ("LostRefusal", "Lost"),
                     ("LostPublication", "LostReceipt")]:
    trace = json.loads((traces / f"refusal{suffix}Test.itf.json").read_text())
    state = trace["states"][-1]["s"]
    writes = int(state["writes"]["#bigint"])
    workflow = {"Found": "Done", "Excluded": "ExecutionExcluded"}[state["review"]["tag"]]
    ack = {"Published": "Accepted", "Refused": "ReceiverRefused"}[state["decision"]["tag"]]
    expected = f"{name}  ({workflow},{writes},LostAuthority {ack})"
    if log.splitlines().count(expected) != 1:
        raise SystemExit(f"Expected exactly one match for {expected}")
    print("Matched", expected)

# Compare both domains with the same four guarded schedules. The model
# abstracts the application-specific follow-up (release or booking).
for name, suffix in [("CancelQueued", "Queued"), ("CancelClaimed", "Claimed"),
                     ("CancelLease", "Lease"), ("DispatchWins", "StartFirst")]:
    trace = json.loads((traces / f"cancel{suffix}Test.itf.json").read_text())
    state = trace["states"][-1]["s"]
    facts = (state["phase"]["tag"], state["everStarted"], state["applied"])
    fx, ai = {
        ("Cancelled", False, False): ("Returned,0,0,200000", "WithdrawnBeforeStart,0"),
        ("Confirmed", True, True): ("Purchased,1,110300,89700", "Done,1"),
    }[facts]
    expected = f"{name}  ({fx})  ({ai})"
    if log.splitlines().count(expected) != 1:
        raise SystemExit(f"Expected exactly one match for {expected}")
    print("Matched", expected)


def final_state(name):
    trace = json.loads((traces / f"{name}Test.itf.json").read_text())
    if trace["#meta"]["status"] != "passed":
        raise SystemExit(f"Unsuccessful Quint run {name}")
    # A final .fail() asserts a disabled action and emits an empty frame.
    return [frame["s"] for frame in trace["states"] if "s" in frame][-1]


def match(name, expected):
    if log.splitlines().count(expected) != 1:
        raise SystemExit(f"{name} expected exactly one {expected}")
    print("Matched", name, expected)


# The Haskell demo also retries after losing the admission acknowledgement,
# finishes dispatch and records a publisher proof. Compare common observations.
for name in ["deadlineOffline", "deadlineTie", "deadlineLate", "deadlineOldGrant"]:
    state = final_state(name)
    arrival = int(state["aAt"]["#bigint"])
    wake = int(state["now"]["#bigint"])
    decision = state["winner"]["tag"]
    started = int(state["started"]["#bigint"]) >= 0
    outcome = {("Approved", True): "Done", ("Approved", False): "AuthorizationExpired",
               ("Expired", False): "ExpiredApproval"}[decision, started]
    match(name, f"AI ({arrival},{wake})  ({arrival},{outcome},{int(started)})")

# Model revision 1 is the fill. The Haskell host also journals claim and
# dispatch, so the fill is revision 6 and the final booking is revision 9.
for scenario, name in [("BeforeCommit", "recoveryBefore"), ("AfterCommit", "recoveryAfter"),
                       ("InFlight", "recoveryRace"), ("AfterBooking", "recoveryReceipt")]:
    state = final_state(name)
    if state["client"]["tag"] != "Known" or state["answer"]["tag"] != state["receipt"]["tag"]:
        raise SystemExit(f"Recovery did not return the saved result in {name}")
    fill_revision = {"ContinuingAt1": 6}[state["answer"]["tag"]]
    bookings = int(state["intents"]["#bigint"])
    match(name, f"FX {scenario}  ({fill_revision},9,Purchased,{bookings},110300)")

# Compare the observable dispatch decision and the queued tail, before draining.
for name in ["Ordered", "Stop"]:
    state = final_state("busy" + name)
    match("busy" + name, f"Busy {name}  {state['phase']['tag']} {int(state['tailCount']['#bigint'])}")
