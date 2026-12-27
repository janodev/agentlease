import AgentLeaseCore
import Darwin
import Foundation
import Testing

extension QueueTests {
    private func highWaiter(_ f: CLIFixture, first: String = "a", last: String = "z") async throws -> CLIProcess {
        let high = try f.agentLease(["exec", "--priority", "high", "--resource", first, "--resource", last,
                                     "--", "/usr/bin/true"])
        do {
            try await waiting(high, in: f)
            return high
        } catch {
            terminate(high.process)
            throw error
        }
    }

    private func probeChild(
        _ paths: AgentLeasePaths, resource: String = "z", environment: [String: String], descriptors: [Int32] = [],
        expected: Int32 = 0
    ) async throws {
        let helper = try builtExecutable(named: "agentlease-spike-helper")
        let child = try await SupervisedSubprocess.run(
            executablePath: helper, arguments: [helper, "probe-lease", paths.rootPath, resource],
            environment: environment, inheritedDescriptors: descriptors
        )
        #expect(child.termination == .exited(expected))
    }

    enum ChildHandoff: CaseIterable, Sendable {
        case descriptorsOnly, secondSet, environmentOnly, changedHome, changedHomeWithoutDescriptor
    }

    @Test("Children see shared outer leases with missing, replaced or redirected markers",
          arguments: ChildHandoff.allCases)
    func childHoldings(handoff: ChildHandoff) async throws {
        let f = try CLIFixture()
        defer { f.remove() }
        let paths = try AgentLeasePaths.open(selectedRoot: f.stateRoot.path)
        // A shared owner has no lock metadata from which to recover its name.
        let first = try ResourceSet(exclusive: [], shared: ["a"])
        let outer = try await LeaseSet.acquire(first, paths: paths, waitSeconds: 2) { lease in
            LockMetadata(resourceName: lease.resource.value, leaseMode: lease.mode, runID: "parent",
                         coordinatorPID: getpid(), childPID: nil, mode: .run, state: .acquired,
                         label: nil, bead: nil, acquiredAt: RunRecord.timestamp())
        }
        defer { outer.release() }
        var descriptors = outer.inheritedDescriptors
        var environment: [String: String] = [:]
        var second: LeaseSet?
        defer { second?.release() }
        switch handoff {
        case .descriptorsOnly:
            break
        case .secondSet, .environmentOnly:
            let additional = try await acquire("b", paths: paths)
            second = additional
            if handoff == .secondSet {
                descriptors += additional.inheritedDescriptors
                environment = [ChildEnvironment.heldResourcesKey: "b", AgentLeasePaths.homeEnvironmentKey: paths.rootPath]
            } else {
                descriptors = []
                environment = ChildEnvironment.build(inherited: [:], stateRoot: paths.rootPath, runID: "second",
                                                     resources: try ResourceSet(["b"]), bead: nil)
                #expect(environment[ChildEnvironment.heldResourcesKey] == "b")
            }
        case .changedHome, .changedHomeWithoutDescriptor:
            let other = try AgentLeasePaths.open(selectedRoot: f.parent.path + "/other")
            environment = ChildEnvironment.build(inherited: [:], stateRoot: paths.rootPath, runID: "first",
                                                 resources: first, bead: nil)
            environment[AgentLeasePaths.homeEnvironmentKey] = other.rootPath
            if handoff == .changedHomeWithoutDescriptor { descriptors = [] }
        }
        let high = try await highWaiter(f)
        defer { terminate(high.process) }
        try await probeChild(paths, environment: environment, descriptors: descriptors)
        outer.release()
        try await result(high)
    }

    @Test("Exec followed by a second set still passes the first dependency to the grandchild")
    func execThenSecondSet() async throws {
        let f = try CLIFixture()
        defer { f.remove() }
        let helper = try builtExecutable(named: "agentlease-spike-helper")
        let ready = f.parent.appendingPathComponent("ready")
        let start = f.parent.appendingPathComponent("start")
        let child = try f.agentLease(["exec", "--resource", "a", "--", helper, "relay-lease",
                                      f.stateRoot.path, ready.path, start.path])
        defer { terminate(child.process) }
        try await waitForMarker(ready, process: child)
        let high = try await highWaiter(f)
        defer { terminate(high.process) }
        try createMarker(start)
        try await result(child)
        try await result(high)
    }

    @Test("A legacy handoff updates only its marker and run ID, leaving the earlier scope intact",
          arguments: [false, true])
    func legacyHandoff(forwarded: Bool) async throws {
        let f = try CLIFixture()
        defer { f.remove() }
        let paths = try AgentLeasePaths.open(selectedRoot: f.stateRoot.path)
        let outer = try await acquire("b", paths: paths)
        defer { outer.release() }
        var env = ChildEnvironment.build(inherited: [:], stateRoot: paths.rootPath, runID: "before",
                                         resources: try ResourceSet(["b"]), bead: nil)
        let legacy = try await hold(f, ["--resource", "a"])
        defer { terminate(legacy.process) }
        env[ChildEnvironment.heldResourcesKey] = "a"
        env[ChildEnvironment.runIDKey] = "legacy"
        if forwarded {
            env = ChildEnvironment.build(inherited: env, stateRoot: paths.rootPath, runID: "next",
                                         resources: try ResourceSet(["b"]), bead: nil)
        }
        let high = try await highWaiter(f)
        defer { terminate(high.process) }
        let other = try await highWaiter(f, first: "b", last: "y")
        defer { terminate(other.process) }
        try await probeChild(paths, environment: env)
        try await probeChild(paths, resource: "y", environment: env)
        terminate(legacy.process)
        outer.release()
        try await result(high)
        try await result(other)
    }

    @Test("Changing home cannot transplant a name or descriptor to another registry")
    func foreignHandoff() async throws {
        let f = try CLIFixture()
        defer { f.remove() }
        let paths = try AgentLeasePaths.open(selectedRoot: f.stateRoot.path)
        let foreign = try AgentLeasePaths.open(selectedRoot: f.parent.path + "/other")
        let outer = try await acquire("a", paths: foreign)
        defer { outer.release() }
        var env = ChildEnvironment.build(inherited: [:], stateRoot: foreign.rootPath, runID: "foreign",
                                         resources: try ResourceSet(["a"]), bead: nil)
        env[AgentLeasePaths.homeEnvironmentKey] = paths.rootPath
        let owner = try await hold(f, ["--resource", "a"])
        defer { terminate(owner.process) }
        let high = try await highWaiter(f)
        defer { terminate(high.process) }
        try await probeChild(paths, environment: env, descriptors: outer.inheritedDescriptors, expected: 75)
    }

    @Test("A descriptor-only handoff remains visible in the middle of a dependency chain")
    func inheritedBridge() async throws {
        let f = try CLIFixture()
        defer { f.remove() }
        let paths = try AgentLeasePaths.open(selectedRoot: f.stateRoot.path)
        let helper = try builtExecutable(named: "agentlease-spike-helper")
        let start = f.parent.appendingPathComponent("start")
        let done = f.parent.appendingPathComponent("done")
        let nested = try f.agentLease(["exec", "--resource", "b", "--", helper, "hold-lease-after-start",
                                        paths.rootPath, start.path, done.path, start.path, "z"])
        defer { terminate(nested.process) }
        _ = try await f.waitForRecord(coordinatorPID: nested.process.processIdentifier, state: .handoffPrepared, process: nested)
        let outer = try await acquire("a", paths: paths)
        defer { outer.release() }
        let ready = f.parent.appendingPathComponent("bridge")
        let bridge = Task {
            try await SupervisedSubprocess.run(
                executablePath: helper, arguments: [helper, "hold-lease", paths.rootPath, ready.path, ready.path, "b"],
                environment: [:], inheritedDescriptors: outer.inheritedDescriptors
            )
        }
        defer { bridge.cancel() }
        let end = ContinuousClock.now + .seconds(2)
        while live(f).isEmpty, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(10)) }
        try #require(live(f).first?.current?.resource.value == "b")
        let high = try await highWaiter(f)
        defer { terminate(high.process) }
        try createMarker(start)
        try await waitForMarker(done, process: nested, timeout: .seconds(2))
        try await result(nested)
        #expect(try await bridge.value.termination == .exited(0))
        outer.release()
        try await result(high)
    }
}
