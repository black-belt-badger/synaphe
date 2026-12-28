# Synaphe architecture

The repository split was agreed on 25 December 2026. Runtime behaviour below is proposed. A workflow describes how state changes. An agent is a workflow in which a model can propose the next action. The application owns the use case, business data and authority to execute that action.

Read the [full architectural analysis](langchain-langgraph-and-synaphe.md) for the upstream call paths, design rationale, Haskell sketches and verification strategy.

## Repository ownership

| Repository | Responsibility |
| --- | --- |
| [synaphe](https://github.com/black-belt-badger/synaphe) | Workflow decisions, scheduling, suspension, recovery, checkpoint contract and Quint models |
| [synaphe-ai](https://github.com/black-belt-badger/synaphe-ai) | Agent behaviour, model and memory interfaces, tool requests and provider adapters |
| [synaphe-persistence](https://github.com/black-belt-badger/synaphe-persistence) | Checkpoint storage implementations and adapter conformance tests |
| [synaphe-demo](https://github.com/black-belt-badger/synaphe-demo) | Executables, application policy, business records and integration examples |

Each repository builds independently today. This diagram shows the intended dependencies once the libraries expose usable APIs. Arrows point from consumers to dependencies.

```mermaid
flowchart BT
    Demo[synaphe-demo] --> AI[synaphe-ai]
    Demo --> Store[synaphe-persistence]
    Demo --> Engine[synaphe]
    AI --> Engine
    Store --> Engine
    AI --> Ollama[ollama-client]
    Demo --> Edgar[sec-edgar-client]
```

The FX example should run with the engine alone. The local agent adds AI and Ollama with no durable store. The EDGAR application combines all three libraries to test approval across a restart. The application supplies the adapters and owns the decision to publish.

## Ports and runtime calls

Arrows below show runtime calls. The application assembles concrete adapters. An adapter implements the interface owned by its consumer.

```mermaid
flowchart TD
    UI[CLI or HTTP] --> App[Application use case]
    App --> Agent[Agent workflow]
    App --> Run[Workflow runtime]
    Agent --> Run
    Run --> Step[Pure transition]
    Run --> Effect[Application action interpreter]
    Effect --> Model[Model port]
    Model --> Ollama[Ollama adapter]
    Model --> Other[Other provider adapters]
    Effect --> Edgar[EDGAR client]
    Effect --> Domain[Business repository]
    Run --> Checkpoint[Checkpoint port]
    Checkpoint --> SQLite[SQLite adapter]
    Checkpoint --> Memory[In-memory adapter]
```

Pure transitions take state and an event and describe the next state and requested action. The runtime schedules work, interprets actions through supplied functions and records progress. A provider adapter may expose native streaming events, continuation identifiers and typed options alongside common operations. Provider research will determine which operations genuinely share semantics.

## Source dependencies

```mermaid
flowchart BT
    App[Application assembly] --> Agent[Agent layer]
    App --> Runtime[Workflow runtime]
    App --> Provider[Ollama adapter]
    App --> SQLite[SQLite adapter]
    Provider --> Agent
    Agent --> Core[Workflow types and transitions]
    Runtime --> Core
    SQLite --> Port[Checkpoint interface]
    Runtime --> Port
```

The core, runtime and checkpoint port live in `synaphe`. The agent and provider adapter belong to `synaphe-ai`, the SQLite adapter to `synaphe-persistence`, and application assembly to `synaphe-demo`. The workflow core can execute a deterministic FX request-for-quote, quote, order and execution cycle. Applications may use the agent loop alone or embed it as a step in an explicitly routed workflow.

## Approval and recovery

```mermaid
stateDiagram-v2
    [*] --> FetchFiling
    FetchFiling --> Analyse
    Analyse --> AwaitApproval
    AwaitApproval --> Analyse: request revision
    AwaitApproval --> Publish: approve
    AwaitApproval --> AwaitApproval: restore pending approval
    Publish --> Completed: record outcome
    Publish --> Recover: crash before recording outcome
    Recover --> Publish: retry under effect policy
    Completed --> [*]
```

In the research example EDGAR provides the filing, Ollama analyses it and the application controls publication. Execution checkpoints track the current position, pending work and recorded results. Agent memory retains conversation context. The business repository owns approved research. These contracts can use one physical database.

A crash after publication and before recording its outcome makes a retry ambiguous. The [Quint models and Haskell replays](../../../verification/quint/README.md) compare plain retry with an external service that atomically records a stable action ID alongside the write. A crash can cause a second send under either policy. The keyed receiver in the model commits one business write across both deliveries.

The [v0.8.18 reference experiment](../../../research/synaphe-v0.8.18/HANDOFF.md) explores the ambiguous publication step with a single fenced provider. An independent SQLite ledger stages proposed row edits before PostgreSQL commits a receipt with the simulated effect. Recovery verifies the complete inventory before using the original answer. This experiment supplies evidence for the proposed recovery model without changing the engine or adapter boundaries.

## Evidence and governance

The [LangGraph traces](../../../verification/langgraph/README.md) show that two processes can pass the same pending-ID check before either commits. The [proposed requirements](../requirements/future.md#approval-and-recovery) address that race at the decision boundary and the lost-reply window at the receiver. [LangChain provider research](https://github.com/black-belt-badger/synaphe/issues/1) remains open. The [#3 checks](../../../verification/quint/README.md) exercise crash schedules and export regression cases. A portable scenario can be run against TypeScript, a Java reference and Haskell.

Record accepted decisions and reversals in [project history](../../../.agents/past.md), effective requirements in [current state](../../../.agents/present.md), and proposals in [future requirements](../requirements/future.md). Review diagrams alongside changes to these boundaries.
