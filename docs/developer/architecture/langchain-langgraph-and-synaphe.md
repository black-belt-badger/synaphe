# From LangChain and LangGraph to Synaphe

Consider a filing analysis application. It fetches a filing from EDGAR, asks Ollama to analyse it, waits for an analyst to approve the result, and publishes the approved research. Four decisions belong to different parties. The application defines what counts as approval. A model can propose a tool call. A runtime decides when a step is runnable. A storage adapter decides how to write its checkpoint. Following those decisions through the TypeScript implementation helps explain the boundaries proposed for Synaphe.

The upstream observations below refer to LangChain.js at `1c9a22ed` and LangGraph.js at `bb9e12c7`. The Synaphe interfaces and guarantees are design candidates. The [architecture overview](README.md) contains the proposed runtime, dependency and approval diagrams.

## 1. How LangChain and LangGraph execute an application

An application can construct a graph directly, invoke a ready-made agent, or invoke an agent from one node of a larger graph. In the ready-made case, LangChain builds the graph and LangGraph runs it. This sequence shows one possible turn through the loop. Checkpoint calls are shown schematically.

```mermaid
sequenceDiagram
    participant App as Application
    participant Agent as LangChain agent
    participant Graph as LangGraph runtime
    participant Node as Model or tool node
    participant API as Provider adapter
    participant Saver as Checkpoint saver
    App->>Agent: Configure model, tools and optional saver
    Agent->>Graph: Register nodes and edges, compile with saver
    App->>Agent: Invoke with input
    Agent->>Graph: Invoke compiled graph
    opt Checkpointing enabled
        Graph->>Saver: Load thread checkpoint and pending writes
    end
    loop While routing selects another node
        Graph->>Node: Run with current state
        alt Model step
            Node->>API: Invoke model with messages and tools
            API-->>Node: Response or tool requests
        else Tool step
            Node->>Node: Invoke registered application tool
        end
        Node-->>Graph: Return update
    end
    opt Checkpointing enabled
        Graph->>Saver: Persist progress
    end
    Graph-->>App: Result via agent
```

| Operation | Owner in the ready-made agent |
|---|---|
| Choose the use case, model, tools and approval policy | Application |
| Construct the graph, register model and tool nodes, supply the saver | LangChain agent |
| Compile the graph, route according to its edges, schedule tasks | LangGraph |
| Bind tool descriptions and invoke the chosen model | LangChain model node and provider adapter |
| Execute the requested application function | Registered tool through the tool node |
| Load checkpoint tuples, record pending writes and save progress | LangGraph execution loop through the saver interface |
| Execute SQL or another storage operation | Concrete saver |

The agent constructs a StateGraph, registers its nodes, passes the configured checkpointer to compile, and ultimately delegates invocation to the graph. The graph then calls those registered functions. This inversion of control explains why runtime calls go both ways. [Graph construction](https://github.com/langchain-ai/langchainjs/blob/1c9a22edc8b858f602abde5a914a867b334af1c8/libs/langchain/src/agents/ReactAgent.ts#L257) · [Compilation](https://github.com/langchain-ai/langchainjs/blob/1c9a22edc8b858f602abde5a914a867b334af1c8/libs/langchain/src/agents/ReactAgent.ts#L703) · [Invocation](https://github.com/langchain-ai/langchainjs/blob/1c9a22edc8b858f602abde5a914a867b334af1c8/libs/langchain/src/agents/ReactAgent.ts#L1241)

A model node binds tools and invokes the model. A tool node dispatches to the selected tool. A hand-written graph node could instead call the Ollama client directly, query EDGAR, or run a pure calculation. SQLite is one saver choice alongside PostgreSQL and in-memory implementations. [Model node](https://github.com/langchain-ai/langchainjs/blob/1c9a22edc8b858f602abde5a914a867b334af1c8/libs/langchain/src/agents/nodes/AgentNode.ts#L403) · [Tool dispatch](https://github.com/langchain-ai/langchainjs/blob/1c9a22edc8b858f602abde5a914a867b334af1c8/libs/langchain/src/agents/nodes/ToolNode.ts#L410) · [Checkpoint reads and writes](https://github.com/langchain-ai/langgraphjs/blob/bb9e12c706d215198d4d77c400da400bc737f8e7/libs/langgraph-core/src/pregel/loop.ts#L993)

## 2. Where the upstream libraries share dependencies

Here an arrow means that a package declares a dependency or peer dependency. The diagram shows the relevant subset.

```mermaid
flowchart TD
    Agent[langchain] --> Graph["@langchain/langgraph"]
    Agent --> Common["@langchain/core"]
    Agent --> Saver["@langchain/langgraph-checkpoint"]
    Graph --> Common
    Graph --> Saver
    Ollama["@langchain/ollama"] --> Common
    Saver --> Common
    SQLite["@langchain/langgraph-checkpoint-sqlite"] --> Saver
    SQLite --> Common
    SQLite --> Driver[better-sqlite3]
```

LangGraph can run independently of the high-level agent package. Its graph and execution machinery use shared runnable, callback, stream and tracing facilities from the core package. Its prebuilt tool node also imports message and tool types. This is a reasonable trade-off for an integrated AI ecosystem. Shared types let a model, tool and graph work together with little translation. A general-purpose workflow engine has a different reuse test: could a team run an FX workflow without importing concepts such as a tool call or a chat message? [Runtime imports](https://github.com/langchain-ai/langgraphjs/blob/bb9e12c706d215198d4d77c400da400bc737f8e7/libs/langgraph-core/src/pregel/index.ts) · [Prebuilt tool node](https://github.com/langchain-ai/langgraphjs/blob/bb9e12c706d215198d4d77c400da400bc737f8e7/libs/langgraph-core/src/prebuilt/tool_node.ts) · [Graph manifest](https://github.com/langchain-ai/langgraphjs/blob/bb9e12c706d215198d4d77c400da400bc737f8e7/libs/langgraph-core/package.json)

| Upstream design choice | What Synaphe should investigate |
|---|---|
| Shared runnable, streaming and tracing abstractions | Can an FX workflow import only execution concepts and still use the same runtime as an agent? |
| Prebuilt agent and tool nodes | Can the agent layer supply all AI-specific nodes through ordinary functions? |
| Common model interfaces | Which operations preserve provider semantics, and which deserve a typed native operation? |
| Checkpointing coordinated with execution | Which decisions can be tested as pure transitions, and which guarantees require a storage protocol? |
| Agent construction on a particular runtime | Can the agent describe decisions using public workflow primitives that applications can also use directly? |

## 3. The proposed layered hexagonal architecture

Putting providers above the application and databases below it is a useful drawing convention. Both are external systems. The architectural decision is which component owns each port and which component supplies an adapter. Application assembly can import the agent library, runtime and concrete adapters while the business rules remain pure. [Ports and adapters](https://alistair.cockburn.us/hexagonal-architecture/)

The layers below show runtime collaboration. Providers and external services sit above the application, storage below it. A CLI, HTTP handler or test driver enters through the same use case. A line from a port to an adapter means that assembly supplied that implementation. The source dependencies for those calls appear in section 6.

```mermaid
flowchart TB
    subgraph External["External providers and services"]
      O[Ollama]
      A[Anthropic]
      I[OpenAI]
      E[SEC EDGAR]
    end
    subgraph Clients["Outbound service adapters"]
      OC[Ollama client]
      AC[Anthropic client]
      IC[OpenAI client]
      EC[EDGAR client]
    end
    subgraph Inside["Application and libraries"]
      direction TB
      Entry[Use case entry point] --> Domain[Application policy and domain rules]
      Domain --> Agent[Agent behaviour]
      Domain --> Engine[Workflow runtime]
      Agent -->|describes a workflow| Engine
      Engine -->|dispatches an action| Handler[Application action interpreter]
      Engine --> Pure[Pure workflow transitions]
      Handler --> Model[Model port]
      Handler --> Filing[Filing retrieval port]
      Handler --> Records[Domain repository port]
      Engine --> Saver[Checkpoint port]
    end
    subgraph Adapters["Outbound storage adapters"]
      SC[SQLite checkpoint adapter]
      PC[PostgreSQL checkpoint adapter]
      PR[PostgreSQL research repository]
      ER[Event store repository]
    end
    subgraph Storage["External storage"]
      S[(SQLite)]
      P[(PostgreSQL)]
      ES[(Event store)]
    end
    Driver[CLI / HTTP / test driver] --> Entry
    Model --> OC --> O
    Model --> AC --> A
    Model --> IC --> I
    Filing --> EC --> E
    Saver --> SC --> S
    Saver --> PC --> P
    Records --> PR --> P
    Records --> ER --> ES
```

The proposed separation can be exercised with four concrete decisions.

1. **The engine owns execution.** State transitions, scheduling, suspension, retries and recovery also apply to a settlement process, release pipeline or insurance claim. Their implementations need no representation of tokens, prompts or tools.
2. **The agent owns the model loop.** It supplies messages and tool descriptions, interprets a model response, and decides when the loop has finished. The application can configure durable execution without passing a database connection to that decision function.
3. **The application owns business meaning.** For EDGAR research it chooses the filing, defines a satisfactory analysis, requires a reviewer where appropriate, and decides which approved output to retain or publish. A model proposing publication is only one input to that policy.
4. **Each persistence contract has an owner.** The runtime must recover pending work. The agent may recall context. The domain must retain an approved record. A deployment can place them in one database while testing and evolving each contract independently.

| Component | Responsibility and reason for the boundary |
|---|---|
| Workflow core | Describe state, events, decisions and transitions. Independent verification and use in ordinary business processes justify keeping AI and storage types outside the core. |
| Runtime | Schedule work, apply routing rules, suspend, resume and recover. Supply interpreters for external actions. Parallel branches require explicit state-merge and failure semantics. |
| Agent layer | Express the model/tool loop, context, structured responses and termination as workflow behaviour. It delegates durability to the runtime. |
| Provider adapters | Implement small common operations where their semantics agree. Preserve native types for provider-specific options, stream events and continuation IDs. |
| Application | Own the business objective, permissions, approval rules and publication decision. Exposing a tool to a model still leaves the application responsible for authorizing its execution. |

Strict separation is valuable between a consumer and concrete infrastructure. Reserving every provider call for the agent layer would also prevent an ordinary deterministic workflow from invoking a model for one predefined step. The general runtime only needs to know how to dispatch that step and observe its outcome.

### Three meanings of persistence

| Contract | Example | Reason it exists |
|---|---|---|
| Workflow checkpoint | Filing run 42 has a draft and is waiting for approval | Recover execution position, pending actions and recorded outcomes for this run |
| Agent memory | Prior observations or an analyst’s preferences | Supply context across turns or runs according to application policy |
| Domain repository | Approved research with its filing identifier and reviewer | Retain authoritative business records with their own consistency and retention rules |

One PostgreSQL deployment could serve all three. Separate interfaces let a test replace the checkpointer with an in-memory implementation while still exercising domain persistence. A provider-issued conversation identifier also has a different lifetime and owner from a local run identifier.

## 4. Three ways an application can use the libraries

```mermaid
flowchart LR
    subgraph FX[Workflow only]
      RFQ --> Quote --> Order --> Execution
    end
    subgraph AI[Agent as entry point]
      Ask --> Model --> Choice{Tool requested?}
      Choice -->|yes| Tool --> Model
      Choice -->|no| Answer
    end
    subgraph Research[Agent inside an explicit workflow]
      Filing --> Validate --> Analyse --> Check{Satisfactory?}
      Check -->|revise| Analyse
      Check -->|yes| Review{Human approval}
      Review -->|revise| Analyse
      Review -->|approve| Store --> Publish
    end
```

The FX application chooses each transition. In the agent loop, a model chooses among tools registered by the application. In the research application, deterministic rules control most transitions and delegate analysis to an agent. The last case tests composability: an inner agent may itself suspend, fail or request a tool while the outer workflow retains authority over publication.

## 5. Expressing the boundaries in Haskell

Ordinary sum types and functions are sufficient to explore the boundary. These signatures illustrate the proposal and do not describe an exported package API.

```haskell
data Decision state action result
  = Continue state
  | Execute state action
  | Suspend state
  | Complete result
  | Fail WorkflowError

type Transition state event action result =
  state -> event -> Decision state action result

type Interpreter action event = action -> IO event

data CheckpointStore checkpoint = CheckpointStore
  { saveCheckpoint :: RunId -> checkpoint -> IO ()
  , loadCheckpoint :: RunId -> IO (Maybe checkpoint)
  }
```

A transition describes the action. Its interpreter runs the effect and returns an event. A real checkpoint must represent the execution position, pending actions and their identities as well as business state. Competing workers also require a concurrency protocol. An unconditional save in this sketch cannot establish exclusive ownership of a run.

```haskell
data TradingAction
  = RequestQuote RFQ | SubmitOrder Order | CancelOrder OrderId

data AgentAction
  = InvokeModel ModelRequest | ExecuteTool ToolRequest
  | RequestApproval ApprovalRequest

data ResearchAction
  = FetchFiling FilingId | AnalyseFiling Filing
  | RequestReview Analysis | PublishResearch Research
```

These illustrate separate domain vocabularies. The runtime can be shared across them. The model interpreter can use the existing Ollama client, while an EDGAR interpreter retrieves a filing without passing through a model API.

## 6. Repository ownership and proposed packages

| Repository | Responsibility |
| --- | --- |
| [synaphe](https://github.com/black-belt-badger/synaphe) | Workflow decisions, scheduling, suspension, recovery, checkpoint contract and Quint models |
| [synaphe-ai](https://github.com/black-belt-badger/synaphe-ai) | Agent behaviour, model and memory interfaces, tool requests and provider adapters |
| [synaphe-persistence](https://github.com/black-belt-badger/synaphe-persistence) | Checkpoint storage implementations and adapter conformance tests |
| [synaphe-demo](https://github.com/black-belt-badger/synaphe-demo) | Executables, application policy, business records and integration examples |

The repositories are established. The following packages are candidates within them. Each scaffold currently builds on its own.

| Candidate module or package | Responsibility | Depends on |
|---|---|---|
| Workflow core | Pure transitions, decisions, run identifiers and protocol types | Basic Haskell types |
| Workflow runtime | Scheduling, pending work, suspension and recovery | Workflow core and checkpoint interface |
| SQLite and PostgreSQL adapters | Implement checkpoint operations | Checkpoint interface and database driver |
| Agent core | Messages, tool requests, termination and agent workflows | Workflow core |
| Provider adapters | Ollama initially, with other providers chosen from research | Agent interfaces and native clients |
| Research demo | Assemble filing retrieval, analysis, approval and persistence | EDGAR client, provider adapter, agent, runtime and concrete storage |

Each arrow below is a proposed compile-time dependency. Names label candidate modules or future packages. The checkpoint contract belongs with the workflow types. The model contract belongs with the agent types. Concrete adapters import the relevant contract, and the application’s assembly code chooses the adapters.

```mermaid
flowchart BT
    Demo[research-demo] --> Agent[agent-core]
    Demo --> Runtime[workflow-runtime]
    Demo --> SQLite[workflow-sqlite]
    Demo --> Ollama[agent-ollama]
    Demo --> Edgar[edgar-client]
    Agent --> Core[workflow-core]
    Runtime --> Core
    SQLite --> Core
    Postgres[workflow-postgres] --> Core
    Ollama --> Agent
    Anthropic[agent-anthropic] --> Agent
    OpenAI[agent-openai] --> Agent
    Ollama --> Client[ollama-client]
```

For example, the runtime calls a supplied checkpoint operation, even though its package imports only the interface in workflow-core. The SQLite implementation also imports workflow-core. Switching the research demo to PostgreSQL changes its assembly dependencies. The pure transition and the model/tool loop keep their signatures. The same reasoning lets an application replace a remote provider with a deterministic test interpreter.

A provider adapter can become a separate package within `synaphe-ai` when a client adds optional dependencies. Likewise, separate SQLite and PostgreSQL packages can share `synaphe-persistence`. The engine must build without either sibling, and the siblings must build without each other.

## 7. Modelling recovery with Quint or TLA+

Consider an FX order. The exchange accepts submission. The worker crashes before recording acceptance. A replacement worker restores a checkpoint in which submission is still pending. Retrying can create a second order. An analogous failure can duplicate publication of approved research. A checkpoint alone cannot resolve whether an external system acted. The external service’s deduplication contract, the stability of the action ID, and the lifetime of that ID all matter. [Upstream interrupt and replay guidance](https://docs.langchain.com/oss/javascript/langgraph/interrupts)

```mermaid
stateDiagram-v2
    [*] --> Running
    Running --> Executing: request action
    Executing --> Running: record result
    Running --> Suspended: await approval
    Suspended --> Running: resume
    Executing --> Recovering: worker crashes
    Running --> Recovering: worker crashes
    Recovering --> Running: restore
    Executing --> Failed: error
    Failed --> Running: authorized retry
    Running --> Completed
    Completed --> [*]
```

| Property to investigate | Question for the model |
|---|---|
| Approval safety | Can an action requiring approval execute before the matching approval is recorded? |
| External effects | Can two submissions create two business effects? Does a stable key with receiver-side deduplication change the answer? |
| Recovery | Can a committed transition disappear after restart? |
| Concurrency | Can two workers claim the same pending action or resume the same suspension? |
| Isolation | Can a response intended for one run or interrupt satisfy another? |
| Determinism | Do identical state and recorded inputs yield identical decisions on replay? |
| Liveness | Under what fairness, retry and external-service assumptions can progress be guaranteed? |
| Cancellation | Can a cancelled run start a new action? How are actions already in flight treated? |

Use Quint to state the storage and scheduling assumptions and explore small executions with two workers. Retain the bounds, commands and counterexamples. A trace that exhibits duplicate execution can become a regression fixture for an interpreter that promises receiver-side deduplication. [Quint](https://quint.sh/) · [Model issue](https://github.com/black-belt-badger/synaphe/issues/3)

## 8. Using Nanolize to inform the design

```mermaid
flowchart TD
    LC[LangChain provider and agent research] --> Evidence[Observed behaviours and gaps]
    LG[LangGraph execution research] --> Evidence
    Evidence --> Req[Candidate EARS requirements]
    Req --> Model[Quint model]
    Model -->|Counterexample| Req
    Evidence --> Fixtures[Portable acceptance scenarios]
    Model -->|Traces| Fixtures
    Req --> Impl[Haskell implementation]
    Fixtures --> Verify[Conformance checks]
    Impl --> Verify
```

Use Nanolize to map capabilities and dependencies, freeze behaviour checks against pinned upstream revisions, and inspect what the verified rewrite retained. Record untested capabilities and carried files separately. A smaller implementation can clarify a boundary, and a passing comparison establishes only the observed cases. [Nanolize verification](https://nvlabs.github.io/nanolize/doc/concepts/verification/)

The [LangGraph comparison](../../../verification/langgraph/README.md) records interrupt, strict resume, SQLite checkpoint, concurrency and retry traces for TypeScript and Python. It identifies the Nanolize checks and the gaps in the retained rewrite evidence. For LangChain, trace a complete model/tool loop and compare provider boundaries. OpenAI Responses can continue from a provider response ID. Anthropic emits distinct thinking and signature events and accepts cache controls at different request boundaries. Compare the native exchange, the adapter’s transformation and the result accessible to the application. Local Ollama gives us a live case and recorded exchanges make the other mappings reproducible. [LangGraph research](https://github.com/black-belt-badger/synaphe/issues/2) · [LangChain research](https://github.com/black-belt-badger/synaphe/issues/1) · [Responses adapter](https://github.com/langchain-ai/langchainjs/blob/1c9a22edc8b858f602abde5a914a867b334af1c8/libs/providers/langchain-openai/src/chat_models/responses.ts) · [Anthropic stream events](https://github.com/langchain-ai/langchainjs/blob/1c9a22edc8b858f602abde5a914a867b334af1c8/libs/providers/langchain-anthropic/src/utils/stream_events.ts)

For each behaviour, decide whether to adopt it, change it deliberately, or leave it outside scope. Capture the reason alongside a language-independent fixture. Run the same scenario through TypeScript, a prospective Java reference and Haskell. The initial end-to-end criterion is a filing analysis that survives restart while waiting for approval and applies a documented policy if publication succeeds just before a crash.


### Architecture decision

[Synaphe #6](https://github.com/black-belt-badger/synaphe/issues/6) separates the workflow engine, agent library, checkpoint implementations and example application. Keep the recovery model with the engine so that every adapter can be tested against the same contract.

Use three examples in `synaphe-demo` to test the boundaries. The FX lifecycle exercises the engine without AI or a database. A local Ollama tool loop exercises agents without durable storage. The EDGAR workflow combines the libraries and checks that a pending approval survives a restart. These are acceptance scenarios for future implementation.
