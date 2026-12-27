---
type: Architecture
title: AgentLease locking core
description: Records filesystem, descriptor, registry coordination, and persistence invariants.
tags: [agentlease, darwin, flock, locking]
---

# Ownership model

`ResourceSet` validates the complete shared and exclusive request before
filesystem access, rejects duplicate names across both modes, and sorts the one
combined set of case-sensitive ASCII resource names by UTF-8 bytes. A lock
filename is the lowercase SHA-256 digest of the validated public resource name.

`LeaseSet` starts its monotonic wait budget before cancellation-aware shared
registry admission, opens every resource file under that claim, then acquires
in the shared sorted order with nonblocking `flock` calls.
Exclusive leases use `LOCK_EX`; shared leases use `LOCK_SH`.
Cancellation is checked before every attempt and after full acquisition. A
failed or cancelled partial acquisition closes acquired descriptors in reverse
order and closes every remaining opened descriptor.

Each opened `FileLock` first obtains a shared claim on the permanent root
`.registry.lock`. It retains that claim while its resource descriptor is open
and awaiting acquisition, then closes the claim after successful ownership or
resource-descriptor closure. A preopened waiter therefore prevents cleanup from
unlinking the inode it will later lock. The execution commands also retain a
shared claim from before initial record publication through acquisition or
acquisition-failure publication. These internal claims remain close-on-exec and
never enter the inherited resource manifest.

After acquisition, `FileLock` retains the requested mode and persistent path,
then duplicates its file description with
`F_DUPFD_CLOEXEC` at descriptor 64 or above and closes the original descriptor.
Production release closes the retained descriptor without calling `LOCK_UN`.
This is required so a supervised child or direct replacement can retain the
same kernel lock after the coordinator closes its reference.
Successful acquisition refreshes the file timestamps before releasing the
pending registry claim, including shared acquisition without rewriting JSON.

# State safety

`AgentLeasePaths` obtains the default home from the effective-user account
database, ignores the mutable `HOME` environment variable, and distinguishes a
missing `AGENTLEASE_HOME` key from an explicitly empty value. It lexically
standardizes the selected root, canonicalizes only its existing parent, creates
only the final root, and rejects symlinks at the root, `locks`, or `runs`.

The root and managed directories are opened and retained with descriptor-relative
operations. Existing directories must be owned by the effective user with mode
`0700`; existing lock files must be regular, singly linked, user-owned files
with mode `0600`. New objects are explicitly corrected to their exact mode so a
restrictive process umask does not make them unusable. The root `.registry.lock`
is permanent and is never unlinked or replaced. Resource lock files keep their
inode through acquisition and ownership; coordinated cleanup may retire old idle
files only under the exclusive registry claim, an independent exclusive resource
flock, and a repeated descriptor/path identity check. See
[Coordinated retention](retention.md).

Each registry claim opens its own file description and releases it by closing.
Status holds a shared claim through enumeration and probes. Inherited exclusive
verification holds a shared claim through descriptor validation and `flock`.
Cleanup attempts its exclusive registry claim without waiting and skips a busy
registry. Resource ownership continues to depend on its own kernel flock.
Async acquisition admission polls nonblocking claims at most every 25 ms and
checks cancellation before attempts and after success. Synchronous inspection,
publication, inherited verification, and direct `FileLock` admission use a
bounded one-second wait, reporting a state-I/O failure if the registry stays busy.

# Diagnostic persistence

Lock metadata is bounded to 4,096 bytes and rewritten in place only while an
exclusive lock is held. Shared holders never mutate the common metadata file,
because multiple in-place truncate/write sequences would race. Metadata failure
is collected as a diagnostic and never changes lock ownership.

Every acquired set can produce the bounded, deterministic
`AGENTLEASE_LEASE_DESCRIPTORS` manifest described in
[Shared resources and inherited descriptor manifest](shared-resources.md).

Run records use an exclusively created mode-`0600` temporary file in the
retained `runs` directory. The store writes completely, syncs the file, renames
within the directory, and syncs the directory. Injected write, file-sync,
rename, and directory-sync failures are covered by tests without exposing a
production command-line switch.
The complete replacement operation holds a shared registry claim, excluding
cleanup while a temporary record is being written or renamed. JSON inode locks
cannot provide this exclusion because replacement changes the named inode.

# Why waiting for a turn cannot introduce a cycle

[Queue admission](queue.md) runs only before the first successful resource
flock of a set. A pending set keeps the shared registry claim, locks its wait
record before publication and removes its own record before releasing that
claim. Queue checks and retries share the monotonic deadline. Kernel retries
sleep up to 25 ms and courtesy retries up to 75 ms. A zero budget checks both
once and never publishes. A failed publication loses precedence, never exclusion.

Consider a stable wait cycle. If every edge means “give way”, each edge goes
to a strictly better rank, ticket or UUID. That cannot return to its start.
A waiter can move to [Run Next](run-next.md) once. A successful promotion
publishes the new rank on a fresh locked inode before the waiter uses it.
It discards the old admission decision, including cached cycle escapes, and
repeats the search with the same outer holdings and deadline. A rank change
cannot introduce a stable cycle. Once published, all new comparisons use
the same strict order, including comparisons made while following edges.

A kernel edge must therefore enter a holder. Partial sets never give way and
within one set kernel waits strictly increase in resource-name order. A mixed
cycle must include a task giving way while it holds a resource from outside
this acquisition. Take the first courtesy edge after a kernel edge. Its source
must be such a nested task. The predecessor it defers to must be able to reach
one of its outer resources along the rest of the cycle.

Before adding that edge, search from the proposed predecessor through both
kinds of possible dependencies. Follow requests to outstanding prefixes and
outer holdings, and follow precedence from requests with no prefix. If any
reachable request names an outer resource of ours, try the kernel directly.
This includes chains through several intermediate holders and courtesy edges.
An ordinary build-slot owner still gives way to a high host waiter even when
another unrelated build wants that slot. Outer names are conservative across
modes. Treat a reported prefix as held. A later acquisition in the same set may
have succeeded without a published progress update. For these additional
possible prefix resources, inspect that process's open files once per search.
A still-pending descriptor and no held descriptor for the same registry
and lock file rule out the edge for this scan. If the evidence is missing,
keep the possible edge. This prevents a second waiter for the same busy
resource from creating a false path back to an unrelated slot owner. Retry
failed progress updates and refresh outer holdings on **every** retry, even
after taking the first lease. A second request in the same process can add
or release an outer lease while this request holds a prefix.

## Visibility across processes

Count completed local sets by registry device and inode. Keep the immediate
`AGENTLEASE_HELD_RESOURCES` marker and descriptor manifest unchanged for
the inherited exclusive guard. `ChildEnvironment.build` also passes
`AGENTLEASE_OUTER_RESOURCES`, a bounded map of registry identities to
outer names. A filtered child environment can preserve these dependencies
with `ChildEnvironment.addingOuterLeases(from:to:)`. A change of home alone
cannot move a set to another registry. A parent that changes the run
ID or marker contributes its new names in addition to the earlier scopes.

Before opening a request's files, inspect this process's existing resource
descriptors. Match each filename to the target registry by device and inode.
On Darwin the `FWASLOCKED` flag on an open file description indicates a
possible holding. Recheck those descriptors on retry. Publish their filenames
too, so a child missing its environment can act as an intermediate holder
even for shared leases with no owner metadata. Only locked schema 2 waits
can establish dependencies. No inspection takes a lock.

A record lock survives SIGSTOP. Check `PROC_PIDTBSDINFO` for a stopped
coordinator before giving way, including on cached probes. Check skipped
coordinators again on retry because SIGCONT does not change the directory.
Recheck the processes visited during a cycle escape on every retry. A change
in stopped state or a failed process lookup invalidates the cached escape.
A continued waiter keeps its original ticket. Only the record lock proves
liveness. A stopped holder keeps all its kernel leases.

## Limits and lock order

The argument assumes cooperating clients in one registry with visible wait
dependencies. A tool without a wait record is invisible to the search.
This includes failed publication. A handoff that drops both descriptors and
dependency hints can hide a holding. Keep inherited descriptors open, and
preserve the scoped hints when the parent will wait for its child.

**Take every other lock before `host:test`. Never acquire one while holding
`host:test`.** For example, a test holds `host:test` and wants the UI lock.
An exclusive performance test waits for that test to finish. A later shared
test already has the UI lock and must yield to the performance test. The UI
wait closes a cycle the registry cannot see. The same applies to leases in
another registry. Also avoid upgrades and kernel-only cycles between sets.

Pause drops any partial set before sleeping, including when a policy names a
slot that sorts after the host lease its holder needs to finish.
