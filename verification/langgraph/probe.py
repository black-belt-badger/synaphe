"""Python subject for the same StateGraph exchange as probe.ts."""
import json
import os
from pathlib import Path
import sys
import time
from typing import TypedDict

from langgraph.checkpoint.sqlite import SqliteSaver
from langgraph.errors import UnknownInterruptError
from langgraph.graph import END, START, StateGraph
from langgraph.types import Command, RetryPolicy, interrupt

directory = Path(sys.argv[1])
action = sys.argv[2]
config = {"configurable": {
    "thread_id": "filing-7", "__pregel_strict_resume": action != "defaultDuplicate",
}}


class Filing(TypedDict, total=False):
    draft: str
    checked: bool
    answer: str
    published: bool


def enter(node):
    with (directory / "entries").open("a") as entries:
        entries.write(node + "\n")


def audit(state):
    enter("audit")
    return {"checked": True}


def review(state):
    enter("review")
    answer = interrupt("Publish " + state["draft"] + "?")
    if action in ("A", "B", "B-yes"):
        (directory / (action + ".ready")).write_text(answer)
        while not (directory / (action + ".go")).exists():
            time.sleep(0.02)
    return {"answer": answer}


class LostReply(Exception):
    pass


first = True


def publish(state):
    global first
    if state["answer"] != "yes":
        return {"published": False}
    if not state["checked"]:
        raise RuntimeError("Missing sibling write")
    with (directory / "writes").open("a") as receiver:
        receiver.write(state["draft"] + "\n")
        receiver.flush()
        os.fsync(receiver.fileno())
    if action == "crash":
        os._exit(73)
    if action == "retry" and first:
        first = False
        raise LostReply()
    return {"published": True}


def graph_input():
    if action == "pause":
        return {"draft": "filing-7"}
    if action == "recover":
        return None
    key = "0" * 32 if action == "unknown" else (directory / "id").read_text()
    return Command(resume={key: "no" if action == "B" else "yes"})


with SqliteSaver.from_conn_string(str(directory / "graph.db")) as saver:
    builder = StateGraph(Filing)
    builder.add_node("audit", audit)
    builder.add_node("review", review)
    builder.add_node("publish", publish, retry_policy=RetryPolicy(
        max_attempts=2, initial_interval=0.001, jitter=False, retry_on=LostReply,
    ))
    builder.add_edge(START, "review")
    builder.add_edge(START, "audit")
    builder.add_edge("review", "publish")
    builder.add_edge("publish", END)
    graph = builder.compile(checkpointer=saver)
    result = "ok"
    try:
        if action != "inspect":
            graph.invoke(graph_input(), config, durability="sync")
    except UnknownInterruptError as error:
        result = error.reason

    snapshot = graph.get_state(config)
    saved = saver.get_tuple(config)
    pending = []
    for _, channel, value in saved.pending_writes:
        if channel == "__interrupt__":
            request, = value
            if action == "pause":
                (directory / "id").write_text(request.id)
            if request.id != (directory / "id").read_text():
                raise RuntimeError("Interrupt ID changed")
            value = request.value
        pending.append([channel, value])
    print(json.dumps({
        "action": action, "result": result, "values": snapshot.values, "next": snapshot.next,
        "checkpoint": saved.checkpoint["channel_values"], "step": saved.metadata["step"],
        "pending": pending,
    }))
