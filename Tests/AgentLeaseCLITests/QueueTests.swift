import AgentLeaseCore
import Darwin
import Foundation
import Testing

@Suite("Queue admission", .serialized)
struct QueueTests {
    // Foundation waitUntilExit pumps a run loop, which can stall a cooperative test executor.
    private func terminate(_ process: Process) {
        guard process.isRunning else { return }
        _ = kill(process.processIdentifier, SIGKILL)
        let end = ContinuousClock.now + .seconds(1)
        while process.isRunning && ContinuousClock.now < end { usleep(1_000) }
    }

    private func live(_ fixture: CLIFixture) -> [WaitRecord] {
        let directory = fixture.stateRoot.appendingPathComponent(WaitRecord.directoryName)
        let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        return (files ?? []).compactMap { WaitRecord.live(at: $0.path) }
    }

    @discardableResult
    private func waiting(_ child: CLIProcess, in fixture: CLIFixture, index: Int = 0) async throws -> WaitRecord {
        let end = ContinuousClock.now + .seconds(4)
        while ContinuousClock.now < end, child.process.isRunning {
            if let record = live(fixture).first(where: {
                $0.coordinatorPID == child.process.processIdentifier && $0.currentIndex == index
            }) { return record }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw CLITestError.markerTimeout("waiter \(child.process.processIdentifier) at \(index)")
    }

    private func result(_ child: CLIProcess, _ code: Int32 = 0, timeout: Duration = .seconds(5)) async throws {
        defer { terminate(child.process) }
        try await waitForProcessExit(child.process, timeout: timeout)
        #expect(child.process.terminationStatus == code, "\(child.errorText())")
    }

    private func hold(_ fixture: CLIFixture, _ args: [String]) async throws -> CLIProcess {
        let marker = fixture.parent.appendingPathComponent("ready")
        let child = try fixture.agentLease(["exec"] + args + [
            "--", "/bin/sh", "-c", "touch \"$1\"; while [ ! -f \"$2\" ]; do sleep .03; done",
            "sh", marker.path, fixture.parent.path + "/release"
        ])
        try await waitForMarker(marker, process: child)
        return child
    }

    @Test("Priority then FIFO even with a stream of shared arrivals", arguments: [false, true])
    func ordering(performance: Bool) async throws {
        let f = try CLIFixture()
        defer { f.remove() }
        let owner = try await hold(f, performance ? ["--kind", "compile"] : ["--kind", "test"])
        defer { terminate(owner.process) }
        let log = f.parent.path + "/order"
        var children: [CLIProcess] = []
        defer { children.forEach { terminate($0.process) } }
        for label in ["first", "second", "high", "high2"] {
            let priority = label.hasPrefix("high") ? "high" : "normal"
            let options = performance ? ["--kind", "performance-test"] : ["--resource", "host:test"]
            let child = try f.agentLease(["exec", "--priority", priority] + options +
                                         ["--", "/bin/sh", "-c", "echo \(label) >> \"$1\"", "sh", log])
            children.append(child)
            let record = try await waiting(child, in: f)
            #expect(record.priority?.rawValue == priority)
        }
        for _ in 0..<8 {
            try await result(f.agentLease(["run", "--kind", "test", "--wait-seconds", "0", "--", "/usr/bin/true"]), 75)
        }
        try createMarker(f.parent.appendingPathComponent("release"))
        try await result(owner)
        for child in children { try await result(child) }
        #expect(try String(contentsOfFile: log, encoding: .utf8) == "high\nhigh2\nfirst\nsecond\n")
        #expect(live(f).isEmpty)
    }

    @Test("A free later lease is reserved across priorities, including zero wait, timeout, cancellation and death")
    func courtesy() async throws {
        let f = try CLIFixture()
        defer { f.remove() }
        let owner = try await hold(f, ["--kind", "compile"])
        defer { terminate(owner.process) }
        let high = try f.agentLease(["exec", "--kind", "performance-test", "--label", "benchmark", "--", "/usr/bin/true"])
        defer { terminate(high.process) }
        #expect(try await waiting(high, in: f).priority == .high)
        for seconds in ["0", "0.15"] {
            let start = ContinuousClock.now
            let probe = try f.agentLease(["run", "--kind", "test", "--wait-seconds", seconds, "--", "/usr/bin/true"])
            try await result(probe, 75)
            if seconds != "0" { #expect(ContinuousClock.now - start >= .milliseconds(140)) }
            let message = probe.errorText()
            #expect(message.contains("behind benchmark"))
            #expect(!message.contains("last owner"))
            #expect(live(f).count == 1)
        }
        let args = ["run", "--kind", "test", "--", "/usr/bin/true"]
        let cancel = try f.agentLease(args)
        defer { terminate(cancel.process) }
        try await waiting(cancel, in: f)
        cancel.process.terminate()
        try await result(cancel, 143)
        #expect(live(f).count == 1)
        let next = try f.agentLease(args)
        defer { terminate(next.process) }
        try await waiting(next, in: f)
        terminate(high.process)
        try await result(next, timeout: .seconds(1))
        #expect(live(f).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.stateRoot.path + "/waits").count == 1)
    }

    @Test("Peers do not reserve future resources, and compatible shared requests can pass")
    func futureResource() async throws {
        let f = try CLIFixture()
        defer { f.remove() }
        let owner = try await hold(f, ["--resource", "host:parallel-test"])
        defer { terminate(owner.process) }
        let peer = try f.agentLease(["exec", "--kind", "parallel-test", "--priority", "high", "--", "/usr/bin/true"])
        defer { terminate(peer.process) }
        try await waiting(peer, in: f)
        for kind in ["test", "performance-test"] {
            try await result(f.agentLease(["run", "--kind", kind, "--wait-seconds", "0", "--", "/usr/bin/true"]))
        }
    }

    @Test("Priority precedence and strict policy decoding")
    func precedence() async throws {
        let f = try CLIFixture()
        defer { f.remove() }
        let owner = try await hold(f, ["--kind", "compile"])
        defer { terminate(owner.process) }
        let path = f.stateRoot.path + "/policy.json"
        let args = ["exec", "--kind", "performance-test"]
        let command = ["--", "/usr/bin/true"]
        for (field, env, option, expected) in [
            ("", nil, nil, "high"), ("normal", nil, nil, "normal"), ("high", "normal", nil, "normal"),
            ("normal", "high", nil, "high"), ("normal", "invalid", "normal", "normal")
        ] as [(String, String?, String?, String)] {
            let extra = field.isEmpty ? "" : ",\"priority\":\"\(field)\""
            try "{\"performance-test\":{\"exclusive\":[\"host:compile\",\"host:test\"]\(extra)}}"
                .write(toFile: path, atomically: true, encoding: .utf8)
            let child = try f.agentLease(args + (option.map { ["--priority", $0] } ?? []) + command,
                                         environment: env.map { ["AGENTLEASE_PRIORITY": $0] } ?? [:])
            defer { terminate(child.process) }
            #expect(try await waiting(child, in: f).priority?.rawValue == expected)
        }
        try await result(f.agentLease(args + command, environment: ["AGENTLEASE_PRIORITY": "urgent"]), 64)
        try await result(f.agentLease(args + ["--priority", "urgent"] + command), 64)
        try #"{"test":{"priority":"urgent","shared":["test"]}}"#.write(toFile: path, atomically: true, encoding: .utf8)
        try await result(f.agentLease(args + command), 64)
    }

    @Test("A partial set drains ahead of a later high request for its prefix")
    func partial() async throws {
        let f = try CLIFixture()
        defer { f.remove() }
        let owner = try await hold(f, ["--resource", "b"])
        defer { terminate(owner.process) }
        let args = ["--resource", "a", "--resource", "b", "--", "/usr/bin/true"]
        let partial = try f.agentLease(["exec"] + args)
        defer { terminate(partial.process) }
        try await waiting(partial, in: f, index: 1)
        let high = try f.agentLease(["run", "--priority", "high"] + args)
        defer { terminate(high.process) }
        try await waiting(high, in: f)
        try createMarker(f.parent.appendingPathComponent("release"))
        for child in [owner, partial, high] { try await result(child) }
    }

    private func acquire(_ resource: String, paths: AgentLeasePaths, seconds: Double = 2, environment: [String: String] = [:]) async throws -> LeaseSet {
        try await LeaseSet.acquire(ResourceSet([resource]), paths: paths, waitSeconds: seconds, environment: environment) { lease in
            LockMetadata(resourceName: lease.resource.value, leaseMode: lease.mode, runID: "test",
                         coordinatorPID: getpid(), childPID: nil, mode: .run, state: .acquired,
                         label: "nested", bead: nil, acquiredAt: RunRecord.timestamp())
        }
    }

    @Test("An earlier set or a parent can finish through direct and transitive dependencies",
          arguments: [false, true], [0, 1, 2])
    func nested(inherited: Bool, bridges: Int) async throws {
        let f = try CLIFixture()
        defer { f.remove() }
        let paths = try AgentLeasePaths.open(selectedRoot: f.stateRoot.path)
        let start = f.parent.appendingPathComponent("start")
        let ready = f.parent.appendingPathComponent("ready")
        var children: [CLIProcess] = []
        defer { children.forEach { terminate($0.process) } }
        let parent: CLIProcess?
        let outer: LeaseSet?
        if inherited {
            let helper = try builtExecutable(named: "agentlease-spike-helper")
            let child = try f.agentLease(["run", "--resource", "c", "--", helper, "hold-lease-after-start",
                                          f.stateRoot.path, start.path, ready.path, start.path, "z"])
            children.append(child)
            _ = try await f.waitForRecord(coordinatorPID: child.process.processIdentifier, state: .running, process: child)
            parent = child
            outer = nil
        } else {
            parent = nil
            outer = try await acquire("c", paths: paths)
        }
        defer { outer?.release() }
        var blocked = "c"
        for resource in ["b", "a"].prefix(bridges) {
            let bridge = try f.agentLease(["exec", "--resource", resource, "--resource", blocked, "--", "/usr/bin/true"])
            children.append(bridge)
            try await waiting(bridge, in: f, index: 1)
            blocked = resource
        }
        let high = try f.agentLease(["exec", "--priority", "high", "--resource", blocked,
                                     "--resource", "z", "--", "/usr/bin/true"])
        children.append(high)
        try await waiting(high, in: f)
        if let parent {
            try createMarker(start)
            try await waitForMarker(ready, process: parent, timeout: .seconds(2))
        } else {
            try await acquire("z", paths: paths).release()
            outer?.release()
        }
        for child in children { try await result(child) }
    }

    @Test("An unrelated outer lease with its own waiter still yields")
    func unrelated() async throws {
        let f = try CLIFixture()
        defer { f.remove() }
        let paths = try AgentLeasePaths.open(selectedRoot: f.stateRoot.path)
        let outer = try await acquire("slot", paths: paths)
        defer { outer.release() }
        let other = try f.agentLease(["exec", "--resource", "slot", "--", "/usr/bin/true"])
        defer { terminate(other.process) }
        try await waiting(other, in: f)
        let owner = try await hold(f, ["--resource", "a"])
        defer { terminate(owner.process) }
        let high = try f.agentLease(["exec", "--priority", "high", "--resource", "a",
                                     "--resource", "z", "--", "/usr/bin/true"])
        defer { terminate(high.process) }
        try await waiting(high, in: f)
        await #expect(throws: LeaseSetError.timedOut("z")) {
            try await acquire("z", paths: paths, seconds: 0)
        }
    }

    @Test("Pause drains, excludes high arrivals and releases on resume, interrupt, termination or death",
          arguments: [0, SIGINT, SIGTERM, SIGKILL])
    func pause(signal: Int32) async throws {
        let f = try CLIFixture()
        defer { f.remove() }
        let owner = try await hold(f, ["--kind", "test"])
        defer { terminate(owner.process) }
        try #"{"extra":{"shared":["gpu"]}}"#.write(toFile: f.stateRoot.path + "/policy.json", atomically: true, encoding: .utf8)
        let pause = try f.agentLease(["pause"])
        defer { terminate(pause.process) }
        let record = try await waiting(pause, in: f, index: 3)
        #expect(record.isPause == true)
        #expect(owner.process.isRunning)
        let duplicate = try f.agentLease(["pause"])
        try await result(duplicate, 1)
        #expect(duplicate.errorText().contains("already"))
        let probe = ["exec", "--priority", "high", "--shared-resource", "gpu", "--wait-seconds", "0", "--", "/usr/bin/true"]
        try await result(f.agentLease(probe), 75)
        try createMarker(f.parent.appendingPathComponent("release"))
        try await result(owner)
        let deadline = ContinuousClock.now + .seconds(3)
        while !live(f).isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(live(f).isEmpty && pause.process.isRunning)
        try await result(f.agentLease(probe), 75)
        if signal == 0 {
            try await result(f.agentLease(["resume"], environment: [PauseSession.resumeSessionKey: UUID().uuidString]))
            #expect(pause.process.isRunning)
            try await result(f.agentLease(["resume"]))
        } else {
            #expect(kill(pause.process.processIdentifier, signal) == 0)
        }
        try await waitForProcessExit(pause.process)
        #expect(PauseSession.activeID(stateRoot: f.stateRoot.path) == nil)
        #expect(pause.errorText().contains("Mac is quiet"))
        try await result(f.agentLease(probe))
    }

    @Test("A pending pause leaves earlier policy resources available to draining holders")
    func pendingPause() async throws {
        let f = try CLIFixture()
        defer { f.remove() }
        let paths = try AgentLeasePaths.open(selectedRoot: f.stateRoot.path)
        let outer = try await acquire("host:test", paths: paths)
        defer { outer.release() }
        let pause = try f.agentLease(["pause"])
        defer { terminate(pause.process) }
        try await waiting(pause, in: f, index: 2)
        try await acquire("host:compile", paths: paths).release()
        try await result(f.agentLease(["resume"]))
        try await result(pause)
        #expect(live(f).isEmpty)
    }

    @Test("An inherited slot normally yields and a courtesy dependency can complete a cycle")
    func courtesyChain() async throws {
        let f = try CLIFixture()
        defer { f.remove() }
        let paths = try AgentLeasePaths.open(selectedRoot: f.stateRoot.path)
        let outer = try await acquire("a", paths: paths)
        defer { outer.release() }
        // The earlier normal waiter wants b,c. It must yield on c to high a,c.
        let first = try f.agentLease(["exec", "--priority", "high", "--resource", "a", "--resource", "c", "--", "/usr/bin/true"])
        defer { terminate(first.process) }
        try await waiting(first, in: f)
        let second = try f.agentLease(["exec", "--resource", "b", "--resource", "c", "--", "/usr/bin/true"])
        defer { terminate(second.process) }
        try await waiting(second, in: f)
        let helper = try builtExecutable(named: "agentlease-spike-helper")
        let marker = f.parent.appendingPathComponent("ready")
        let child = try f.agentLease(["exec", "--resource", "slot", "--", helper, "hold-lease",
                                     f.stateRoot.path, marker.path, marker.path, "b"])
        defer { terminate(child.process) }
        let nested = try await waiting(child, in: f)
        #expect(nested.outerResources == ["slot"])
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        try await acquire("b", paths: paths).release()
        outer.release()
        for p in [first, second, child] { try await result(p) }
    }
    @Test("Current readers preserve the old schema and close queue descriptors on exec")
    func queueDescriptors() async throws {
        struct LegacyWait: Decodable {
            let schemaVersion: Int
            let coordinatorPID: Int32
            let resourceLeases: [ResourceLease]
            let startedAt: String
        }
        let f = try CLIFixture()
        defer { f.remove() }
        let owner = try await hold(f, ["--resource", "a"])
        defer { terminate(owner.process) }
        let paths = try AgentLeasePaths.open(selectedRoot: f.stateRoot.path)
        let first = Task { try await acquire("a", paths: paths, seconds: 5) }
        defer { first.cancel() }
        let end = ContinuousClock.now + .seconds(3)
        while live(f).isEmpty, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(10)) }
        let second = Task { try await acquire("a", paths: paths, seconds: 5) }
        defer { second.cancel() }
        while live(f).count != 2, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(10)) }
        let record = try #require(live(f).first)
        let file = URL(filePath: paths.rootPath + "/waits/" + (try #require(record.id)) + ".json")
        let legacy = try JSONDecoder().decode(LegacyWait.self, from: Data(contentsOf: file))
        #expect(legacy.schemaVersion == 1)
        #expect(legacy.coordinatorPID == getpid())
        #expect(legacy.resourceLeases == record.resourceLeases)
        #expect(legacy.startedAt == record.startedAt)
        var descriptors: [Int32] = []
        for fd in 3..<min(4096, getdtablesize()) {
            var bytes = [CChar](repeating: 0, count: Int(PATH_MAX))
            guard fcntl(fd, F_GETPATH, &bytes) == 0 else { continue }
            let name = String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            if name.hasPrefix(paths.rootPath + "/waits") {
                descriptors.append(fd)
                #expect(fcntl(fd, F_GETFD) & FD_CLOEXEC != 0)
            }
        }
        // Two publication files and their directories, plus an independent probe.
        #expect(descriptors.count >= 5)
        var pid: pid_t = 0
        let shell = "/bin/sh"
        let script = "exec /usr/sbin/lsof -p $$ | /usr/bin/grep -F '/waits/'"
        let argv = [strdup(shell), strdup("-c"), strdup(script), nil]
        defer { for value in argv { free(value) } }
        var arguments = argv
        try #require(posix_spawn(&pid, shell, nil, nil, &arguments, environ) == 0)
        var status: Int32 = 0
        #expect(waitpid(pid, &status, 0) == pid)
        #expect(status == 256)
        first.cancel()
        second.cancel()
        _ = try? await first.value
        _ = try? await second.value
    }

    @Test("A different inherited registry and a leftover old wait cannot bypass high work")
    func registryAndLegacyIsolation() async throws {
        let f = try CLIFixture()
        defer { f.remove() }
        let other = try CLIFixture()
        defer { other.remove() }
        let foreign = try await hold(other, ["--resource", "a"])
        defer { terminate(foreign.process) }
        let paths = try AgentLeasePaths.open(selectedRoot: f.stateRoot.path)
        let owner = try await hold(f, ["--resource", "a"])
        defer { terminate(owner.process) }
        let high = try f.agentLease(["exec", "--priority", "high", "--resource", "a", "--resource", "z", "--", "/usr/bin/true"])
        defer { terminate(high.process) }
        try await waiting(high, in: f)
        let slot = try await acquire("slot", paths: paths)
        defer { slot.release() }
        let legacy = WaitRecord(coordinatorPID: getpid(), resourceLeases: try ResourceSet(["a", "slot"]).leases,
                                startedAt: RunRecord.timestamp())
        let old = URL(filePath: paths.rootPath + "/waits/" + UUID().uuidString + ".json")
        try JSONEncoder().encode(legacy).write(to: old)
        try #require(chmod(old.path, 0o600) == 0)
        let environment = [AgentLeasePaths.homeEnvironmentKey: other.stateRoot.path, ChildEnvironment.heldResourcesKey: "a"]
        await #expect(throws: LeaseSetError.timedOut("z")) {
            try await acquire("z", paths: paths, seconds: 0, environment: environment)
        }
        #expect(FileManager.default.fileExists(atPath: old.path))
    }
}
