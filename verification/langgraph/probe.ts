import { appendFileSync, existsSync, readFileSync, writeFileSync } from "node:fs";
import { setTimeout as sleep } from "node:timers/promises";
import { Annotation, Command, END, START, StateGraph, interrupt, isUnknownInterruptError } from "@langchain/langgraph";
import { SqliteSaver } from "@langchain/langgraph-checkpoint-sqlite";

const [, , dir, action] = process.argv;
const file = (name: string) => dir + "/" + name;
const saver = SqliteSaver.fromConnString(file("graph.db"));
const config = {
  configurable: { thread_id: "filing-7", __pregel_strict_resume: action !== "defaultDuplicate" },
  durability: "sync" as const,
};

const Filing = Annotation.Root({
  draft: Annotation<string>(),
  checked: Annotation<boolean>(),
  answer: Annotation<string>(),
  published: Annotation<boolean>(),
});

async function review(state: typeof Filing.State) {
  appendFileSync(file("entries"), "review\n");
  const answer = interrupt("Publish " + state.draft + "?");
  if (["A", "B", "B-yes"].includes(action)) {
    writeFileSync(file(action + ".ready"), answer);
    while (!existsSync(file(action + ".go"))) await sleep(20);
  }
  return { answer };
}

class LostReply extends Error {}
let first = true;
function publish(state: typeof Filing.State) {
  if (state.answer !== "yes") return { published: false };
  if (!state.checked) throw new Error("Missing sibling write");
  // The receiver commits independently of the graph checkpoint.
  appendFileSync(file("writes"), state.draft + "\n", { flush: true });
  if (action === "crash") process.exit(73);
  if (action === "retry" && first) {
    first = false;
    throw new LostReply();
  }
  return { published: true };
}

const graph = new StateGraph(Filing)
  .addNode("audit", () => {
    appendFileSync(file("entries"), "audit\n");
    return { checked: true };
  })
  .addNode("review", review)
  .addNode("publish", publish, { retryPolicy: {
    maxAttempts: 2, initialInterval: 1, jitter: false, logWarning: false,
    retryOn: (error) => error instanceof LostReply,
  } })
  .addEdge(START, "review")
  .addEdge(START, "audit")
  .addEdge("review", "publish")
  .addEdge("publish", END)
  .compile({ checkpointer: saver });

function input(): Parameters<typeof graph.invoke>[0] {
  if (action === "pause") return { draft: "filing-7" };
  if (action === "recover") return null;
  const id = action === "unknown" ? "0".repeat(32) : readFileSync(file("id"), "utf8");
  return new Command({ resume: { [id]: action === "B" ? "no" : "yes" } });
}

let result = "ok";
try {
  if (action !== "inspect") await graph.invoke(input(), config);
} catch (error) {
  if (!isUnknownInterruptError(error)) throw error;
  result = error.reason;
}
const snapshot = await graph.getState(config);
const tuple = await saver.getTuple(config);
if (!tuple) throw new Error("Missing checkpoint");
const pending = (tuple.pendingWrites ?? []).map(([, channel, value]) => {
  if (channel !== "__interrupt__") return [channel, value];
  const [request] = value as { id: string; value: string }[];
  if (action === "pause") writeFileSync(file("id"), request.id);
  if (request.id !== readFileSync(file("id"), "utf8")) throw new Error("Interrupt ID changed");
  return [channel, request.value];
});
console.log(JSON.stringify({
  action, result, values: snapshot.values, next: snapshot.next,
  checkpoint: tuple.checkpoint.channel_values, step: tuple.metadata?.step, pending,
}));
saver.db.close();
