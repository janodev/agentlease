---
type: Architecture
title: Run Next
description: Promote one live acquisition without changing its deadline or its kernel leases.
tags: [agentlease, queue, admission]
---

# One acquisition

`agentlease queue` lists live waits in the selected registry. `agentlease
promote <wait-id>` requests Run Next for a full wait UUID from that list.
The viewer passes the observed registry and that UUID to the same command.
A PID, label, run ID or row number could identify another wait by the time
the user clicks. Recheck the locked record even if it was just displayed.

Run Next applies to this acquisition only. Keep the original normal or high
priority for diagnostics. A later phase gets a new UUID and starts with its
usual priority. There is no Run Next value for a policy, option or environment
variable. Wait records use schema 2 and require `isPromoted`. A mixed queue
cannot preserve precedence or show all dependencies to the cycle search.
Drain the queue and rebuild every participant together before switching.

# Order and progress

Compare pause, Run Next, high, normal, then the original monotonic ticket
and UUID. Promotion time does not change FIFO among promoted requests.
A higher class reserves its whole request. At the same rank only the earlier
waiter's current resource counts. Shared readers remain compatible.
An existing holder keeps every lock. A partial set may be promoted but
still completes in resource order without giving way. It can only affect
who yields to its remaining work. Stopped waiters keep their rank for when
they continue and lose precedence while stopped.

Only a waiter can change its own published rank. First atomically replace
the locked record with a new locked one. Only on success adopt that rank
locally, discard the cached admission decision and acknowledge the request.
The rename invalidates directory snapshots and closing the previous file
description invalidates cached probes. A race with admission can still let
one task through. Never restart a deadline or bypass cancellation.

A request moves up at most once. In any stable set of waits the strict
ordering and the search for paths back to outer holders in [the locking
core](locking-core.md) still apply. The same comparator must be used for
admission, potential dependencies, queue display and the viewer. The
existing bounds on visibility and external lock order still apply.

# Signalling and failure

Use a private `waits/.<UUID>.next` file only when a command requests
promotion. The command holds a shared registry claim, checks for a live,
runnable, non-pause wait and takes an exclusive nonblocking flock on this
control file. Concurrent commands may observe the published result or retry.
Recheck the target after claiming the control file. Never signal a PID.
Open relative to validated directories, without following symlinks, with
close-on-exec and owner-only permissions. Validate file identity before
removing a path.

On its existing retry loop, the waiter checks for a request addressed to
its own UUID. A stale file without a live command lock has no effect.
The command starts with an empty file. After publishing Run Next the
waiter writes a single acknowledgement byte to that inode. The command
can read it even when the waiter has already started work and removed
its wait record. It also checks for an already promoted live record.
Only the command holding the control lock removes that file. A duplicate
cannot change the ticket. A vanished wait is never replaced with a
different target.

A killed waiter loses both precedence and ownership according to its
kernel descriptors. A killed requester can leave an inert control file.
The existing exclusive registry cleanup removes abandoned files in
`waits`. A promotion already accepted survives closing the viewer or
killing the requesting command. Only resource flocks grant leases.

A live request sampled before a timeout or crash may already be in flight.
A command that times out reports that acceptance is unknown. A missing
wait must be checked against the acknowledgement again before reporting
it gone. Always bind the viewer action to the registry that supplied the
displayed wait, even when the process holds leases in another registry.

# Command results

`queue --json` returns schema version 1 and an `entries` array in admission
order, with stopped waiters last. Each entry has `id`, `coordinatorPID`,
`priority`, `startedAt`, `current` (a resource and mode), `isPause`,
`isPromoted` and `isStopped`. The optional `label` describes the task.
`priority` is the base priority, even for a promoted wait.

`promote` exits 0 on acceptance, including a repeat for a live runnable
promoted request. It exits 1 if that wait is gone, stopped or a pause,
64 for invalid arguments and 70 on a state error or an acknowledgement
timeout. Recheck `queue` after a timeout.
