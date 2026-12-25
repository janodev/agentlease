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
