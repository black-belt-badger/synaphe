# Who gets to start a second workflow?

An invoice arrives twice, with a different bank order attached the second time. An HTTP client retries its request to publish after losing the first response. Both callers can supply fresh request IDs. We still need to decide whether they mean the same piece of work.

**Design rule.** The application chooses which requests compete. Synaphe binds the first valid input for that key to one run and one live store. A later caller can retrieve that run, including its terminal state. Changing the input under the same key is an explicit conflict.

[Reference implementation](src/Synaphe/Runtime.hs) · [Running examples](examples/StartDemo.hs) · [Concurrency tests](test/StartSpec.hs)

## Installation and use

Install one registry per authoritative application scope. Pass the resulting handle to every start handler. The key projection is fixed when the registry is created, so a client cannot submit a different key alongside the same input.

```haskell
purchases <- newRegistryWithOwnership "bookshop/purchases" P.purchaseKey P.orderKeys P.purchase
approvals <- newRegistry "editor/publications" A.publicationKey A.workflow

result <- startOrLoad purchases 5 purchaseInput
case result of
  Right (Created rid store) -> observe rid store
  Right (Loaded  rid store) -> observe rid store
  Left (StartConflict rid)  -> reportConflict rid
  Left (OwnershipConflict rid) -> reportOrderOwner rid
  Left (StartRejected err)  -> reportInvalid err
```

The example callbacks above represent host policy. The executable driver is in StartDemo. Neither Created nor Loaded authorizes I/O. Both callers can attempt to advance the same run through the normal revision check, outbox, lease and dispatch protocol. A resumed worker must be able to pick up pending work even if the original creator disappeared before doing anything.

### Public surface

```haskell
newRegistry :: (Eq key, Eq i)
            => String -> (i -> key) -> Workflow i s e a err r
            -> IO (Registry i err (Store (Session i s e a err r) a))

newRegistryWithOwnership :: (Eq key, Eq resource, Eq i)
                         => String -> (i -> key) -> (i -> [resource])
                         -> Workflow i s e a err r
                         -> IO (Registry i err (Store (Session i s e a err r) a))

startOrLoad :: Registry i err store -> Time -> i
            -> IO (Either (StartError err) (Start store))
```

The registry constructor is private. The application supplies a stable namespace, key projection and workflow definition once. Synaphe compares the full canonical input with Eq. The start time is separate from the input. Omit transport request IDs, changing trace IDs and arrival timestamps from canonical input. Include every field that changes the authorised action, including immutable target versions. Avoid Eq instances that compare identifiers alone.

| Current binding | Incoming request | Observable result |
|---|---|---|
| Absent | A resource already belongs to another run | OwnershipConflict, no new binding or hold |
| Absent | Invalid start with available resources | StartRejected, key remains free |
| Absent | Valid start with available resources | Created, one initial state and its queued work |
| Present | Equal input | Loaded with the original ID and live store |
| Present | Different input | StartConflict with the bound ID, no store returned |

Lookup comes before initialisation. An FX retry arriving at tick 100 can find its purchase even though the quote expired at tick 7. A conflicting request cannot replace a finished, declined or faulted run. Loading does not revalidate a historic quote, advance the clock, grant a lease, append a turn or rearm a timer. The host still owns tick and catchUp. An authorized caller who lost a start response can submit the same input again.

### Two invoices, one bank order

The bookshop binds both its primary invoice key and the bank OrderId derived from the submitted order. These are independent uniqueness rules. A combined (invoice, order) key would permit both kinds of collision. Sharing an order can otherwise let the second invoice reuse a real fill and book it twice. The bank correctly deduplicates that command.

| With a $2,500 budget | Fills | Bank cost | Budget booked |
|---|---:|---:|---:|
| Invoice-only control, both use order 7 | 1 | $1,103 | $2,206 |
| Shared ownership registry, both request order 7 | 1 | $1,103 | $1,103 |
| Distinct invoices and orders 7 and 8 | 2 | $2,206 | $2,206 |

The primary key is checked first. An exact retry always loads its original run. A changed input under an existing primary key gets StartConflict. For a new primary key, all requested resources must be free. Any overlap yields OwnershipConflict with the owning run ID. Admission installs all resource bindings, the primary key and the initial run together. An unsuccessful start takes none of them. The 32-caller test races two invoices over one order and checks this binding again after purchase.

The ordinary newRegistry installs no additional ownership constraints. The engine is unaware of invoices and bank orders. The application defines the resource projection and scope. The example uses one OrderId per client request within the bookshop, including when a different bank offers a quote for that request. Assign separate authoritative namespaces only for genuinely independent resources.

### Why there are two comparisons

| Example | Key within the registry | Full input compared on reuse |
|---|---|---|
| [Purchase](examples/Purchasing.hs) | Invoice number within one shop budget | Invoice including amount, request ID and chosen order including its quote |
| [Approval](examples/Approval.hs) | Application publication ID and revision within one editor | ID, revision and immutable draft reference |

Putting the order ID in the purchase key would allow both orders to start. Comparing only the invoice number would mislead the caller into thinking the second order was accepted. An intentional replacement needs an explicit business rule for the old purchase. There is no implicit reopening or generation bump.

The approval input used to be unit. The application now assigns publication identity before asking the model. A proposal with a different identity, revision, tool or target is rejected before review. The example fixes the tool to publish. A changed target under the same revision conflicts. An explicitly new revision gets its own workflow and approval. The previous approval cannot settle it. The example assumes the draft reference points to immutable content. Production authorization must enforce that assumption and control who may request a new revision.

## Reproducing the failures

Run `bash check.sh`. Compare the independent stores and shared registry lines in the demo. They use the actual budget, simulated bank, approval workflow and publisher. Each external operation happens inside a guarded dispatch callback.

| Observed | Independent stores | Shared registry |
|---|---:|---:|
| Orders filled for invoice 101 | 2 | 1 |
| Bank cost | $2,206 | $1,103 |
| Budget booked | $1,103 | $1,103 |
| Model calls | 2 | 1 |
| Human prompts | 2 | 1 |
| Tool dispatches | 2 | 1 |
| Publications | 1 | 1 |

The two legitimate orders have different IDs, 7 and 8. The control deliberately attaches both to invoice 101. Their equal prices let both see the same existing hold. The bank fills each order and the budget books just once. The registry refuses the second order before it can request a reservation.

The publisher already deduplicates a stable operation key, so counting only publications would hide three kinds of duplicate work. Keep receiver protection. A crash or delayed delivery within a single run can still create an ambiguous external outcome.

## Concurrency and identity

The reference implementation uses one MVar for the registry's sequence, primary index and resource owners. Checking the key, comparing the original input, creating the initial store and publishing its binding all occur within one modifyMVarMasked operation. Only successful creation increments the sequence. No external callback runs under the registry lock. One shared IORef holds the run directory and their inboxes, enabling atomic message binding across runs. This simple linear index favours readability over throughput.

| Identity | Owned by | Example |
|---|---|---|
| Business key | Application | Invoice 101 within the shop |
| Run ID | Registry | RegisteredRun "bookshop/purchases" 1 |
| Message key | Authenticated sender within its tenant | Original dashboard decision 7 |
| Logical effect | Workflow | This run's order label |
| Workflow attempt | Interpreter | First attempt of that order |
| Lease generation | Store | Current dispatch authority |
| External operation ID | Receiver contract | Bank order ID 7 |

The start tests synchronize 32 threads without sleeps. Identical starts produce one Created and 31 Loaded. Proposals from all returned handles then race for one effect. One commits, 31 reload. In the mixed FX race, 16 callers request each order. Either can win. The winning group sees one Created and 15 Loaded. The other group sees 16 conflicts. The test then actually executes the winning order and retries both inputs after completion.

The suite also exercises distinct invoices with identical amounts, invalid first inputs, mismatched model proposals, a new revision, denial, retained faults and a generic timer workflow. The handwritten saga, bank, budget and simulator keep their original code and dependencies.

## Boundary of the guarantee

A namespace string labels run IDs. It does not connect two separately allocated registries. A new registry, process restart or openIsolated bypasses the existing authority. Never create a new registry per request or share one textual namespace across independent producers of externally visible IDs. Scope the registry to an authenticated tenant and workflow family. Authenticate before returning a store or revealing a conflicting run ID.

The registry retains entries for its lifetime, including terminal runs. A production backend must enforce uniqueness on both (scope, business key) and (scope, resource), retain the canonical input, pinned definition and original outcome, and commit the binding with the initial workflow and work atomically. Concurrent installations and upgrades must consult that same durable binding. Reload after uncertain commits. Protect the budget owner separately if other clients can submit orders outside this registry. Neither the registry nor a lease grants exactly-once execution at an external receiver.

## Changes for existing users

Use startOrLoad for application entry. The old low-level open operation is now named openIsolated for tests and deliberate negative controls. RunId retains its explicit numeric constructor for simulation and adds RegisteredRun for runtime-issued IDs. The approval example takes Publication and uses definition version 8. Purchase and quotes use version 5. The [lifecycle changes](LIFECYCLE.md) add new causes and a dispatch turn. Older histories require the original interpreter or explicit migration.
