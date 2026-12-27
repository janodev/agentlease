import AgentLeaseCore
import Darwin
import Foundation
import Testing

extension QueueTests {
    func setStopped(_ child: CLIProcess, _ stopped: Bool) async throws {
        let pid = child.process.processIdentifier
        try #require(kill(pid, stopped ? SIGSTOP : SIGCONT) == 0)
        let until = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < until {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
               (info.pbi_status == 4) == stopped { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw CLITestError.markerTimeout("stopped state \(pid)")
    }

    @Test("Stopped waiters lose courtesy even for cached probes, and regain it on continue",
          arguments: [false, true])
    func stoppedWaiter(pause: Bool) async throws {
        let f = try CLIFixture()
        defer { f.remove() }
        let owner = try await hold(f, ["--kind", "compile"])
        defer { terminate(owner.process) }
        let high = try f.agentLease(pause ? ["pause"] : ["exec", "--kind", "performance-test", "--", "/usr/bin/true"])
        defer { terminate(high.process) }
        try await waiting(high, in: f)
        let probe = ["exec", "--kind", "test", "--wait-seconds", "0", "--", "/usr/bin/true"]
        try await result(f.agentLease(probe), 75)
        let cached = try f.agentLease(["exec", "--kind", "test", "--", "/usr/bin/true"])
        defer { terminate(cached.process) }
        try await waiting(cached, in: f)
        try await setStopped(high, true)
        try await result(f.agentLease(probe))
        try await result(cached, timeout: .seconds(1))
        try await setStopped(high, false)
        try await result(f.agentLease(probe), 75)
        if pause {
            try await result(f.agentLease(["resume"]))
            try await result(high)
        }
    }

    @Test("An existing waiter notices SIGCONT without any change to the waits directory")
    func continuedPredecessor() async throws {
        let f = try CLIFixture()
        defer { f.remove() }
        let paths = try AgentLeasePaths.open(selectedRoot: f.stateRoot.path)
        let compile = try await hold(f, ["--kind", "compile"])
        defer { terminate(compile.process) }
        let test = try await acquire("host:test", paths: paths)
        defer { test.release() }
        let high = try f.agentLease(["exec", "--kind", "performance-test", "--resource", "z",
                                     "--", "/usr/bin/true"])
        defer { terminate(high.process) }
        try await waiting(high, in: f)
        try await setStopped(high, true)
        try await result(f.agentLease(["exec", "--resource", "z", "--wait-seconds", "0", "--", "/usr/bin/true"]))
        let waitingTest = try f.agentLease(["exec", "--kind", "test", "--", "/usr/bin/true"])
        defer { terminate(waitingTest.process) }
        try await waiting(waitingTest, in: f)
        // Allow several 25 ms kernel retries to cache the stable directory.
        try await Task.sleep(for: .milliseconds(125))
        try await setStopped(high, false)
        test.release()
        try await Task.sleep(for: .milliseconds(175))
        #expect(waitingTest.process.isRunning)
        terminate(high.process)
        try await result(waitingTest)
    }

    @Test("A stopped waiter cannot supply a false path around a runnable high request")
    func stoppedBridge() async throws {
        let f = try CLIFixture()
        defer { f.remove() }
        let paths = try AgentLeasePaths.open(selectedRoot: f.stateRoot.path)
        let owner = try await hold(f, ["--resource", "b"])
        defer { terminate(owner.process) }
        let outer = try await acquire("c", paths: paths)
        defer { outer.release() }
        let stopped = try f.agentLease(["exec", "--priority", "high", "--resource", "b",
                                        "--resource", "c", "--", "/usr/bin/true"])
        defer { terminate(stopped.process) }
        try await waiting(stopped, in: f)
        try await setStopped(stopped, true)
        let runnable = try f.agentLease(["exec", "--priority", "high", "--resource", "b",
                                         "--resource", "z", "--", "/usr/bin/true"])
        defer { terminate(runnable.process) }
        try await waiting(runnable, in: f)
        // The runnable high waiter cannot depend on the stopped waiter's turn.
        await #expect(throws: LeaseSetError.timedOut("z")) {
            try await acquire("z", paths: paths, seconds: 0)
        }
        try await setStopped(stopped, false)
        try await acquire("z", paths: paths, seconds: 0).release()

        // Now let a nested waiter reach the kernel through this path,
        // then stop the bridge while the kernel lock is still busy.
        let z = try f.agentLease(["exec", "--priority", "high", "--resource", "z", "--", "/bin/sleep", "15"])
        defer { terminate(z.process) }
        _ = try await f.waitForRecord(coordinatorPID: z.process.processIdentifier, state: .handoffPrepared, process: z)
        let nested = Task { try await acquire("z", paths: paths, seconds: 3) }
        defer { nested.cancel() }
        _ = try await waitingLocally(in: f, index: 0)
        try await Task.sleep(for: .milliseconds(125))
        try await setStopped(stopped, true)
        try await Task.sleep(for: .milliseconds(75))
        terminate(z.process)
        try await Task.sleep(for: .milliseconds(125))
        #expect(live(f).contains { $0.coordinatorPID == getpid() })
        try await setStopped(stopped, false)
        try await nested.value.release()
    }

    @Test("A stopped owner still excludes a conflicting lease until the owner runs")
    func stoppedOwner() async throws {
        let f = try CLIFixture()
        defer { f.remove() }
        let owner = try await hold(f, ["--resource", "b"])
        defer { terminate(owner.process) }
        let partial = try f.agentLease(["exec", "--priority", "high", "--resource", "a",
                                        "--resource", "b", "--resource", "z", "--", "/usr/bin/true"])
        defer { terminate(partial.process) }
        try await waiting(partial, in: f, index: 1)
        try await setStopped(partial, true)
        for (resource, expected) in [("a", Int32(75)), ("z", 0)] {
            try await result(f.agentLease(["exec", "--resource", resource, "--wait-seconds", "0",
                                           "--", "/usr/bin/true"]), expected)
        }
    }

    private func waitingLocally(in f: CLIFixture, index: Int, holding: String? = nil) async throws -> WaitRecord {
        let until = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < until {
            if let record = live(f).first(where: { wait in
                wait.coordinatorPID == getpid() && wait.currentIndex == index
                    && (holding.map { wait.outerResources?.contains($0) == true } ?? true)
            }) { return record }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw CLITestError.markerTimeout("local wait record at \(index)")
    }

    @Test("A partial request publishes a later set so a nested waiter can see the path back")
    func newlyHeldSet() async throws {
        let f = try CLIFixture()
        defer { f.remove() }
        let paths = try AgentLeasePaths.open(selectedRoot: f.stateRoot.path)
        let helper = try builtExecutable(named: "agentlease-spike-helper")
        let start = f.parent.appendingPathComponent("start")
        let ready = f.parent.appendingPathComponent("ready")
        let nested = try f.agentLease(["exec", "--resource", "b", "--", helper, "hold-lease-after-start",
                                        f.stateRoot.path, start.path, ready.path, start.path, "z"])
        defer { terminate(nested.process) }
        _ = try await f.waitForRecord(coordinatorPID: nested.process.processIdentifier, state: .handoffPrepared, process: nested)
        let partial = Task {
            try await LeaseSet.acquire(ResourceSet(["a", "b"]), paths: paths, waitSeconds: 6) { lease in
                LockMetadata(resourceName: lease.resource.value, leaseMode: lease.mode, runID: "test",
                             coordinatorPID: getpid(), childPID: nil, mode: .run, state: .acquired,
                             label: "partial", bead: nil, acquiredAt: RunRecord.timestamp())
            }
        }
        defer { partial.cancel() }
        let original = try await waitingLocally(in: f, index: 1)
        let later = try await acquire("c", paths: paths)
        defer { later.release() }
        let high = try f.agentLease(["exec", "--priority", "high", "--resource", "c",
                                     "--resource", "z", "--", "/usr/bin/true"])
        defer { terminate(high.process) }
        try await waiting(high, in: f)
        // The high waiter depends on c, this process needs b, and b's owner wants z.
        let refreshed = try await waitingLocally(in: f, index: 1, holding: "c")
        #expect(refreshed.id == original.id)
        try createMarker(start)
        try await waitForMarker(ready, process: nested, timeout: .seconds(2))
        try await result(nested)
        let completed = try await partial.value
        #expect(completed.resources.map(\.value) == ["a", "b"])
        #expect(original.outerResources?.contains("c") != true)
        completed.release()
        later.release()
        try await result(high)
    }

    @Test("An oversized library label cannot make a live high request invisible")
    func largeLabel() async throws {
        let f = try CLIFixture()
        defer { f.remove() }
        let paths = try AgentLeasePaths.open(selectedRoot: f.stateRoot.path)
        let owner = try await hold(f, ["--resource", "a"])
        defer { terminate(owner.process) }
        let label = "build " + String(repeating: "🌊", count: 300_000)
        let high = Task {
            try await LeaseSet.acquire(ResourceSet(["a", "z"]), paths: paths, waitSeconds: 6, priority: .high) { lease in
                LockMetadata(resourceName: lease.resource.value, leaseMode: lease.mode, runID: "test",
                             coordinatorPID: getpid(), childPID: nil, mode: .run, state: .acquired,
                             label: label, bead: nil, acquiredAt: RunRecord.timestamp())
            }
        }
        defer { high.cancel() }
        let record = try await waitingLocally(in: f, index: 0)
        let text = try #require(record.label)
        #expect(text.hasPrefix("build "))
        #expect(text.utf8.count <= 256)
        #expect(label.hasPrefix(text))
        try await result(f.agentLease(["exec", "--resource", "z", "--wait-seconds", "0", "--", "/usr/bin/true"]), 75)
        high.cancel()
        _ = try? await high.value
    }
}
