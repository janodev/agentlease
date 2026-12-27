---
type: Verification
title: AgentLease verification map
description: Maps original scenarios, shared leases, and coordinated retention to automated regression coverage.
tags: [agentlease, testing, verification]
status: implemented
---

# Test strategy

Swift Testing suites combine focused core checks with real subprocesses and
isolated `AGENTLEASE_HOME` roots. Marker files and monotonic deadlines establish
lifecycle barriers; fixed sleeps are not used as the primary synchronization
mechanism. The root `make test` target builds the package and runs every suite.

# Original required-scenario map

| Scenario | Primary coverage |
| ---: | --- |
| 1 | `LeaseSetTests.contentionAndIndependence` |
| 2 | `LeaseSetTests.contentionAndIndependence` |
| 3 | `LeaseSetTests.sortedMultiLockOrder` |
| 4 | `LeaseSetTests.partialAcquisitionCleanup`, `positiveDeadlineCoversSet` |
| 5 | `RunCommandTests.argumentsRecordsAndOutput`, `ExecCommandTests.streamsEnvironmentAndRecord` |
| 6 | `RunCommandTests.signalTeardown` |
| 7 | `RunCommandTests.signalTeardown`, `SupervisedSubprocessTests.cancellationReapsProcessGroup` |
| 8 | `RunCommandTests.supervisorDeathRetention`, `SupervisedSubprocessTests.inheritedLockSurvivesCoordinatorSIGKILL` |
| 9 | `ExecCommandTests.streamsEnvironmentAndRecord`, `signalAndCrashRelease` |
| 10 | `ExecCommandTests.descendantRetention` |
| 11 | `RunCommandTests.nestedInvocation`, `StatusCommandTests.heldFreeAndNested` |
| 12 | `AgentLeasePathsTests.rejectsUnsafePaths`, `FileLockTests.rejectsUnsafeLockFiles`, `StatusProbeTests.unexpectedEntries` |
| 13 | `RunCommandTests.staleRecordDoesNotBlock` |
| 14 | `StatusProbeTests.heldAndFree`, `StatusCommandTests.heldFreeAndNested` |
| 15 | `ExecutionPolicyTests.argumentCommitment`, run and exec exact-argument tests |
| 16 | `RunCommandTests.argumentPrivacyAndNullInput`, `ExecCommandTests.streamsEnvironmentAndRecord` |
| 17 | Run and exec `signalDuringAcquisition` tests |
| 18 | Shared path-policy tests plus run and exec executable-format tests |
| 19 | Run and exec preflight tests plus publication-precedence tests |
| 20 | `FileLockTests.descriptorPolicyAndExplicitRelease`, supervised inheritance tests, and `ExecCommandTests.signalAndCrashRelease` |
| 21 | `RunCommandTests.signalTeardown` |
| 22 | Shared executable-preflight tests plus run and exec launch-error tests |
| 23 | `LeaseSetTests.deadlineEdges`, `positiveDeadlineCoversSet`, and `RunCommandTests.timeoutCleanup` |
| 24 | `AgentLeasePathsTests` safe-layout, symlink, concurrent-creation, and restrictive-umask tests |
| 25 | Run child-environment and exec streams/environment tests |
| 26 | `RunCommandTests.runningPublicationFailure`, `terminalPublicationPrecedence` |
| 27 | `AgentLeasePathsTests.stateRootSelection`, unsafe-path tests, and `RunCommandTests.invalidInputBeforeState` |
| 28 | `StatusProbeTests` and `StatusCommandTests.unexpectedEntries` |
| 29 | `LeaseSetTests.metadataFailureIsBestEffort` and runner terminal-order tests |

# AgentLease 2 regression map

| Contract | Primary coverage |
| --- | --- |
| Shared holders coexist and exclude exclusive holders | `FileLockTests.sharedAndExclusiveCompatibility`, `RunCommandTests.sharedResourceCompatibility` |
| Mixed modes use one sorted set and reject all duplicates | `ResourceNameTests.mixedLeaseModes`, `rejectsInvalidValues`, `RunCommandTests.rejectsCrossModeDuplicate` |
| Shared holders never race on common metadata | `LeaseSetTests.sharedMetadataIsReadOnly` |
| Status derives shared/exclusive mode from `flock` and handles release between probes | `StatusProbeTests.sharedModeAndReleaseRace`, `RunCommandTests.sharedResourceCompatibility` |
| Manifest encoding is deterministic, bounded, sorted, and rejects unsafe fields | `ExecutionPolicyTests.inheritedLeaseManifest` |
| Real `run` and `exec` children receive exact open descriptors, modes, and persistent paths | Run and exec `leaseDescriptorManifest` tests plus the helper's `verify-lease-manifest` command |
| A cooperating child can establish one validated inherited exclusive lease without a second lock namespace | `InheritedExclusiveLeaseGuardTests` mode, inode, and live contention checks |
| Stale manifest values are removed and overwritten | `ExecutionPolicyTests.childEnvironment` and both CLI manifest tests |
| Run records retain each resource mode in schema 2 | Run and exec `leaseDescriptorManifest` tests |
| Mixed shared/exclusive descriptors survive coordinator death through the child and retain exact compatibility | `RunCommandTests.mixedModeSupervisorDeathRetention` |

# Lease policy regression map

| Contract | Primary coverage |
| --- | --- |
| Standard kinds, replaced and added kinds, and extra resources | `LeasePolicyTests` |
| An unusable file or unknown kind stops the command before it runs | `LeasePolicyTests.unusableFiles`, `RunCommandTests.kindErrorsStopTheCommand` |
| `run` and `exec` acquire the resources of a kind | `RunCommandTests.kindSelectsResources` |

# Wait record regression map

| Contract | Primary coverage |
| --- | --- |
| A record exists exactly while a process waits, and names everything it asked for | `LeaseSetTests.waitRecordLifetime` |
| Cancellation and timeout remove the record | `LeaseSetTests.abandonedWaitRecord` |
| A record that cannot be written does not affect acquisition | `LeaseSetTests.waitRecordFailureIsBestEffort` |
| Cleanup removes what a killed process left, and nothing while a process waits | `RegistryRetentionTests.leftoverWaitRecords` |

# AgentLease 2.1 retention regression map

The [retention contract](retention.md) uses kernel ownership as the deletion
oracle, with explicit assertions on file existence and inode identity.

| Contract | Primary coverage |
| --- | --- |
| Preopened waiters exclude retirement; unrelated acquisition still succeeds; held inodes survive and retired resources recreate safely | `RegistryRetentionTests.pendingOpenAndRecreation` |
| Shared and exclusive holders preserve every historical record referencing their resource | `RegistryRetentionTests.heldResourcesProtectHistoricalRuns` |
| Preview preserves files; old inactive history expires; recent completion and live acquiring coordinators remain | `RegistryRetentionTests.recordRetention` |
| Unsafe links, permissions, directories, unexpected names, and malformed JSON remain untouched with reported errors | `RegistryRetentionTests.unsafeEntriesFailClosed`, `CleanupCommandTests.unsafeRecordFailure` |
| Evidence protections, fresh locks, default-off automatic cleanup, invalid protection values, daily throttle, busy skips, and permanent gate identity | `RegistryRetentionTests.keepAndDailyThrottle`, `pendingOpenAndRecreation` |
| Production CLI preview/execute JSON honors digest, canonical path, and run-ID protection flags | `CleanupCommandTests.previewExecuteAndEvidenceKeep` |
| Interrupted atomic publication, age and run ID protection, live claims, locked files and unsafe lookalikes | `CleanupCommandTests.interruptedRunPublication` |
| A real inherited descendant keeps the old resource inode and historical run after direct replacement exits | `CleanupCommandTests.descendantHeldResource` |
| SIGTERM cancels registry admission before publishing a record or starting a child while cleanup retains the exclusive gate | `CleanupCommandTests.signalDuringRegistryAdmission` |

# Platform evidence

The Core's optional raw-file output and working-directory parameters have
focused coverage in `SupervisedLoggingTests`: exact argument handling, separated
binary streams larger than capture limits, native exit/signal results,
caller-owned descriptor lifetime after success and post-spawn failure, and
descendant lease retention with redirection enabled. Its immediate group-kill
case checks cancellation with a live leader and a signal-ignoring descendant.
Graceful cancellation with an ignoring leader and coordinator-death proofs
remain in `SupervisedSubprocessTests` and the CLI lifecycle suites.

The integration suite runs against Swift 6.4 and the macOS 27 SDK. Swift
Subprocess behavior that affects session creation, descriptor inheritance,
signal defaults, process-group escalation, and reaping remains covered by the
dedicated spike suite described in
[Swift Subprocess integration](subprocess-integration.md).

# Queue checks

Run `make test` for process ordering, nested ownership, cancellation and pause.

| Regression | Process checks in `QueueTests` |
| --- | --- |
| Stopped and continued waiters, cached probes and retained kernel locks | `stoppedWaiter`, `continuedPredecessor`, `stoppedBridge`, `stoppedOwner` |
| Filtered or replaced environments, direct handoff, nested scopes and registry identity | `childHoldings`, `execThenSecondSet`, `legacyHandoff`, `foreignHandoff` |
| An inherited descriptor or a later set in the middle of a cycle | `inheritedBridge`, `newlyHeldSet` |
| Startup after a crash, delayed cancellation and a stopped quiet pause | `pauseBeginning`, `staleResume` |
| Oversized labels from library clients | `largeLabel` |
| Run Next ordering, concurrent requests, stale UUIDs, immediate handoff and pause | `runNextOrder`, `runNextSameProcess`, `runNextPause` |
| Partial acquisition, real SIGSTOP and SIGKILL, timeout and two intermediate holders | `runNextPartial`, `runNextTimeout`, `runNextCycle`, `runNextUnreportedPrefix` |
| Failed publication, interrupted controls, wrong registry and unsafe files | `runNextSafety`, `runNextSignalLifetime`, `runNextCurrentRecords` |

The startup test holds the real control flock across a simulated publication
gap. The delayed writer test overwrites the cancellation slot while a real
pause is stopped. Both drive the production `resume` executable.

Use temporary registries and one release build for all Run Next participants.
Set `new` to the release binary and `old` to the baseline for the CPU
comparison only. Keep the matching `agentlease-spike-helper` beside `new`.

~~~sh
python3 Scripts/check-stream.py "$new"
python3 Scripts/check-pause-race.py "$new"
python3 Scripts/stress-queue.py "$new" 240
python3 Scripts/wait-cpu.py "$old" 30
python3 Scripts/wait-cpu.py "$new" 30
python3 Scripts/wait-cpu.py "$new" 2 --slots
python3 Scripts/wait-cpu.py "$new" 2 --cycle
~~~

The stress driver samples live UUIDs and races promotion commands against
kills and timeouts. It drains finite batches so higher ranks cannot hide
a stuck normal request. Each admitted child takes independent nonblocking
shadow locks for its declared modes. After every batch the driver probes every resource and
verifies exclusive cleanup removed the abandoned records and idle files. The
CPU check samples aggregate user and system time of 20 settled waiters only.
Use `--slots` for 20 separate outer leases or `--cycle` to add a high request
for all those slots and the busy host resource. Both use the five-second
test helper beside the binary, so use a short sample. Neither the resource
owner nor the extra high request contributes to the measured CPU time.
