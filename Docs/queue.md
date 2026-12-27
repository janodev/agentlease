---
type: Architecture
title: Queue admission
description: Live wait records, priority, progress and compatibility.
tags: [agentlease, queue, flock]
---

# Admission

Before trying its first flock, and on every retry of that first lock, a
request compares its whole set with live waiters. Order by pause, high,
normal, then monotonic start tick and UUID. A higher class reserves every
requested resource. Within a class only the earlier request's current
(first unacquired) resource counts. Conflict requires the same name and
at least one exclusive mode. Immediate failures publish nothing. Sleep and
cancellation use the acquisition budget. Once any lock in this set is held,
only ordinary sorted flock acquisition remains. A racing admission may win
once. Nothing can bypass the kernel.

# Evidence

Keep schema 1 and add optional rank, tick, identity, label and current index.
Exclusively flock a private close-on-exec temporary descriptor before atomic
rename. Replace on progress with another locked inode under the same name.
Read and check the same descriptor with F_GETLK, never acquiring a probe
lock. Cache immutable records between directory changes but recheck liveness
before yielding. Remove only our own record under shared registry admission.
Old unlocked records never confer precedence. Only exclusive registry cleanup
removes abandoned records. Old tools still contend on exactly the same files.
Leave lock metadata compatible. Keep policy files free of priority fields
until all strict readers have been replaced.

# Progress

Queue edges strictly improve rank. A cycle needs a kernel dependency, hence
a holder. A partial set never yields. A process holding earlier sets (tracked
with registry-scoped reference counts), or inheriting names from its parent,
normally yields too. Search from the proposed blocker through potential kernel and queue dependencies.
If a reachable waiter needs something held locally, omit this courtesy edge.
Recompute on retries. This cuts the
edge even when the immediate predecessor needs nothing held locally and a
chain of intermediate requests leads back to us. Include legacy records as
conservative hints only for this escape. See the [progress argument](locking-core.md) for assumptions and limitations.
Callers must still avoid intrinsic cycles between separate acquisitions,
including upgrades and acquiring host locks in reverse order.

# Pause

A single foreground coordinator owns a separate permanent control file flock
and requests the union of the policy exclusively with internal pause rank.
Publish a unique session token for resume, which requests cancellation of
that session without signaling a PID. Check while acquiring and holding.
Inspect contention with F_GETLK. If a race prevents taking the full set,
release the prefix before sleeping. On exit close all descriptors. A dead coordinator cannot leave a live pause.
The viewer uses kernel evidence and invokes an independent command for control.
