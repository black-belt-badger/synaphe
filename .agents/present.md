# Current state

Synaphe owns the workflow engine, checkpoint interface and recovery model. The [four-repository architecture](../docs/developer/architecture/README.md) assigns agents to synaphe-ai, concrete checkpoint stores to synaphe-persistence and application assembly to synaphe-demo. Keep the engine independent of all three.

The Stack and Hpack scaffold builds an empty library and a discovered QuickCheck replay fixture. Research issues #1 and #2 and the Quint work in #3 inform the future API. No durable runtime or recovery guarantee is available yet.
