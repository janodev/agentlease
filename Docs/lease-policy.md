---
type: Reference
title: Lease policy
description: Defines the kinds of work, the resources each takes, and the file that changes them.
tags: [agentlease, configuration, coordination]
---

# Kinds of work

`agentlease run --kind <kind>` and `agentlease exec --kind <kind>` take the resources
that the lease policy assigns to a kind. Makefiles and scripts then only say what
they do, and a rule changes in one place. `LeasePolicy` gives tools built on
`AgentLeaseCore` the same answer.

| Kind | Exclusive | Shared | For |
| --- | --- | --- | --- |
| `compile` | `host:compile` | | Anything that compiles |
| `test` | | `host:test` | Tests that run one at a time, or mostly wait |
| `parallel-test` | `host:parallel-test` | `host:test` | Suites that keep every core busy |
| `performance-test` | `host:compile`, `host:test` | | Measurements that need a quiet Mac |

Compile first and test after, as separate commands. `swift test` compiles too, and
would do so without `host:compile`. `--resource` and `--shared-resource` add to the
resources of a kind.

# The file

The optional `policy.json` in the state root, by default `~/.agentlease/policy.json`,
replaces the resources of the kinds it names and can add others. Kinds it does not
name keep the resources above.

```json
{
  "parallel-test": { "exclusive": ["host:parallel-test"], "shared": ["host:test"] }
}
```

It is read by each command when it starts, so a change does not affect work that
already runs or waits. Two commands only exclude each other through a resource they
both name. After removing or renaming one, let earlier work finish first.

A missing file means the kinds above. A file that is not valid, that others can
write, or that has an unknown key stops the command with exit code 64, because going
on could run work without its leases. So does an unknown kind.

The policy is cooperative like every lease: it has no effect on a command that is
not started through AgentLease or a tool that uses it.

# Priority and compatibility

**Do not put a priority key in ~/.agentlease/policy.json until every tool,
including every independently linked adapter, has been rebuilt.** One such
key anywhere makes older strict readers reject the whole policy, even for
an unrelated kind. Leave the existing file unchanged during rollout.

The standard priority of performance-test is high. All other kinds, including
new ones, default to normal. Replacing resource lists without a priority keeps
that default. A standard kind can change only its priority and keep its standard
lists. For example, after all readers support it, a policy can contain

~~~json
{"compile":{"priority":"high"},"render":{"exclusive":["gpu"],"priority":"normal"}}
~~~

The run and exec option --priority overrides AGENTLEASE_PRIORITY, which
overrides the kind. Both accept exactly normal or high. An invalid selected
value is an error. Direct callers get the kind priority on ResourceSet and
LeaseSet.acquire applies the environment unless explicitly overridden.
Tools predating priority silently ignore this variable, even with an
invalid value. They also ignore queue precedence, so a continuous stream of
older tools can starve a pause or performance test. High priority has no
quota or aging rule. Conflicting high requests can starve normal work.

[Run Next](run-next.md) can promote a live wait above high priority. Only
`agentlease promote <wait-id>` requests it. Policy values stay normal or high.
Promotion ends with the acquisition, even if the command starts another phase.

Pause takes the union of all configured names exclusively, including shared
names, ahead of Run Next and both configured priorities. It reads the policy
once. Do not change the policy while paused. See [queue admission](queue.md).
