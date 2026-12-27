---
type: Architecture
title: Queue admission
description: Live wait records, priority, progress and pause.
tags: [agentlease, queue, flock]
---

# Admission

Before trying its first flock, and on every retry of that first lock, a
request compares its whole set with live waiters. Order by pause, Run Next,
high, normal, then monotonic start tick and UUID. A higher class reserves every
requested resource. Within a class only the earlier request's current
(first unacquired) resource counts. Conflict requires the same name and
at least one exclusive mode. Immediate failures publish nothing. Sleep and
cancellation use the acquisition budget. Once any lock in this set is held,
only ordinary sorted flock acquisition remains. A racing admission may win
once. Nothing can bypass the kernel.

[Run Next](run-next.md) promotes exactly one waiting request. It retains its
base priority, ticket and deadline. Pauses always have precedence. Rebuild
the CLI, viewer and linked clients together before enabling promotion.

There is no aging or quota. Conflicting high requests can keep normal work
waiting indefinitely. Tools predating priority ignore the queue and even
invalid values of `AGENTLEASE_PRIORITY`. A stream of older clients can starve
a pause or performance test. Keep policy files free of priority fields until
all strict readers have been replaced.

# Evidence

Schema 2 wait records require an `isPromoted` flag and include the base
priority, pause flag, ticket, identity, label, current index and outer
holdings. Only locked schema 2 records can participate in this queue.
Bound the label to 256 UTF-8 bytes and apply the same 1 MiB record limit
on write and read. Exclusively flock a private close-on-exec temporary
descriptor before atomic rename. Replace on progress with another locked
inode under the same name. Read and check the
same descriptor with `F_GETLK`. Never acquire a probe lock.

A stopped coordinator keeps its record lock but loses precedence until
continued. Exclude its request from the cycle search while it cannot run.
Recheck both the lock and stopped state before yielding, including
when using a cached probe. SIGCONT invalidates a decision to skip a stopped
waiter even when the directory has not changed. The original ticket survives.
Old unlocked records never confer precedence. Remove only our own record under
shared registry admission. Only exclusive registry cleanup removes abandoned
records.

# Progress

Queue edges strictly improve rank. A cycle needs a kernel dependency, hence
a holder. A partial set never yields. A process holding earlier sets or
inheriting leases normally yields too. Search from the proposed blocker through
potential kernel and queue dependencies. If a reachable waiter needs something
held locally, omit this courtesy edge. Continue to refresh outer holdings
after taking a prefix so other processes can find paths through this waiter.

The search cannot see a tool with no wait record or a wait in another lock
system. Take all other locks, including UI locks and leases in other registries,
before `host:test`. Never wait for them while holding it. See the [progress
argument](locking-core.md) for descriptor checks, handoffs and examples.

# Pause

One coordinator holds the permanent `.pause.lock` exclusively. It clears the
slots, writes a fresh session UUID and only then exclusively locks
`.pause.ready`. A duplicate cannot change readiness. A reader checks readiness
between matching reads of the UUID under the control lock. This distinguishes
startup from a crashed session's stale token. Both descriptors are close-on-exec.

Resume waits through startup. It pins the observed UUID and writes it into
the second slot. It repairs an overwritten request until the session ends or
the five-second deadline expires. A delayed request cannot cancel a different
session. Normal teardown drops readiness, clears the slots and closes the
control descriptor. A crash drops both locks. The viewer only probes the files
and invokes an independent command for control.

Pause requests the policy union exclusively at internal pause rank. It checks
contention with `F_GETLK` and releases any prefix before sleeping if it loses
a race. A stopped pending pause loses its turn. A stopped quiet pause still
holds actual resource locks. Resume never signals a PID. Continue the job
(for example with `fg` in its original shell) so it can observe a pending
cancellation and release its locks.
