# Learnings — core

**Reading a rule is not applying it.** For any rule below that bears on the decision in front of you, name the rule and say what it changes about that decision — or say that it does not apply, which is also an answer.


## Boundaries between processes, containers and namespaces
- When a value is produced in one process, container or namespace and consumed in another, check the consumer resolves it in the same namespace and lifetime, because every serious 2026-09-17 joint-test defect was a local fact taken as the session's.
- When a fix rests on a derived value (a path, a mapped id) or on unit tests alone, run the real path once before calling it done, because the session_create host-path fix passed its tests while the live write probe still failed (2026-09-17).

## Tests and the real host
- Before a test runs the aidc CLI or a script that can reach docker or kubectl, put stubs first on PATH and refuse to run unless `command -v` finds the stubs, because a real docker on PATH once started a broker on the owner's host (2026-11-28).
- When a test cleans up on a signal, make INT and TERM exit (`trap ... EXIT; trap 'exit 143' TERM`), and never run a suite under `timeout` or with an admin KUBECONFIG set, because a suite stopped by `timeout` deleted its stubs, ran on against the real docker, and logged the owner's git container out of GitHub (2026-12-23).
