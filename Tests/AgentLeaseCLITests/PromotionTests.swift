import AgentLeaseCore
import Darwin
import Foundation
import Testing

extension QueueTests {
    private struct Queue: Decodable {
        let schemaVersion: Int
        let entries: [Entry]

        struct Entry: Decodable {
            let id: String
            let coordinatorPID: pid_t
            let priority: LeasePriority
            let label: String?
            let current: ResourceLease
            let isPromoted: Bool
            let isStopped: Bool
            let isPause: Bool
        }
    }

    private func queue(_ fixture: CLIFixture) async throws -> [Queue.Entry] {
        let child = try fixture.agentLease(["queue", "--json"])
        try await result(child)
        let report = try JSONDecoder().decode(Queue.self, from: Data(child.outputText().utf8))
        #expect(report.schemaVersion == 1)
        return report.entries
    }

    @Test("Only locked current-schema records can receive Run Next")
    func runNextCurrentRecords() async throws {
        let f = try CLIFixture()
        defer { f.remove() }
        let owner = try await hold(f, ["--resource", "a"])
        defer { terminate(owner.process) }
        let child = try f.agentLease(["exec", "--resource", "a", "--", "/usr/bin/true"])
        defer { terminate(child.process) }
        let record = try await waiting(child, in: f)
        let active = try #require(record.id)
        let id = UUID().uuidString
        let file = f.stateRoot.appendingPathComponent("waits/\(id).json")
        var copy = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
        copy["schemaVersion"] = 1
        copy["id"] = id
        copy["isPromoted"] = true
        try JSONSerialization.data(withJSONObject: copy).write(to: file)
        try #require(chmod(file.path, 0o600) == 0)
        let fd = open(file.path, O_RDWR | O_CLOEXEC)
        try #require(fd >= 0)
        defer { _ = close(fd) }
        try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
        #expect(try await queue(f).map(\.id) == [active])
        try await result(f.agentLease(["promote", id]), 1)
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(try await queue(f).first?.isPromoted == false)
    }

    @Test("Run Next beats high, retains the original ticket and coalesces duplicate commands")
    func runNextOrder() async throws {
        let f = try CLIFixture()
        defer { f.remove() }
        let owner = try await hold(f, ["--kind", "compile"])
        defer { terminate(owner.process) }
        var children: [CLIProcess] = []
        defer { children.forEach { terminate($0.process) } }
        let order = f.parent.path + "/order"
        var initial: [WaitRecord] = []
        for label in ["ordinary", "high", "first", "last"] {
            let level = label == "high" || label == "last" ? "high" : "normal"
            let child = try f.agentLease([
                "exec", "--priority", level, "--kind", "compile", "--label", label, "--",
                "/bin/sh", "-c", "echo \"$1\" >> \"$2\"", "sh", label, order
            ])
            children.append(child)
            initial.append(try await waiting(child, in: f))
        }
        let ids = try initial.map { try #require($0.id) }
        let before = try await queue(f)
        #expect(before.map(\.id) == [ids[1], ids[3], ids[0], ids[2]])
        #expect(before.allSatisfy { $0.current.resource.value == "host:compile" })
        // Promote the younger high waiter first. Promotion order must not replace ticket order.
        try await result(f.agentLease(["promote", ids[3].lowercased()]))
        let commands = try (0..<10).map { _ in try f.agentLease(["promote", ids[2]]) }
        defer { commands.forEach { terminate($0.process) } }
        for command in commands { try await result(command) }
        let after = try await queue(f)
        #expect(after.map(\.label) == ["first", "last", "high", "ordinary"])
        #expect(after.map(\.priority) == [.normal, .high, .high, .normal])
        #expect(after.map(\.isPromoted) == [true, true, false, false])
        #expect(after.first?.coordinatorPID == children[2].process.processIdentifier)
        for record in initial {
            #expect(live(f).first { $0.id == record.id }?.ticket == record.ticket)
        }
        let text = try f.agentLease(["queue"])
        try await result(text)
        let output = text.outputText()
        #expect(output.contains(ids[2]) && output.contains("Run Next") && output.contains("host:compile"))
        #expect(owner.process.isRunning)
        #expect(!FileManager.default.fileExists(atPath: order))
        try createMarker(f.parent.appendingPathComponent("release"))
        try await result(owner)
        for child in children { try await result(child) }
        #expect(try String(contentsOfFile: order, encoding: .utf8) == "first\nlast\nhigh\nordinary\n")
        #expect(try await queue(f).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.stateRoot.path + "/waits").isEmpty)
        try await result(f.agentLease(["promote", ids[2]]), 1)
    }

    @Test("Run Next immediately escapes a cached courtesy wait and never targets a later wait in the same process")
    func runNextSameProcess() async throws {
        let f = try CLIFixture()
        defer { f.remove() }
        let owner = try await hold(f, ["--kind", "compile"])
        defer { terminate(owner.process) }
        let high = try f.agentLease(["exec", "--kind", "performance-test", "--", "/usr/bin/true"])
        defer { terminate(high.process) }
        try await waiting(high, in: f)
        let paths = try AgentLeasePaths.open(selectedRoot: f.stateRoot.path)

        func localID() async throws -> String {
            let end = ContinuousClock.now + .seconds(2)
            while ContinuousClock.now < end {
                if let id = live(f).first(where: { $0.coordinatorPID == getpid() })?.id { return id }
                try await Task.sleep(for: .milliseconds(5))
            }
            throw CLITestError.markerTimeout("local waiter")
        }

        let first = Task { try await acquire("host:test", paths: paths, seconds: 3) }
        defer { first.cancel() }
        let id = try await localID()
        try await result(f.agentLease(["promote", id]))
        // The record may have vanished before the promoting CLI gets a second poll.
        try await first.value.release()
        let second = Task { try await acquire("host:test", paths: paths, seconds: 3) }
        defer { second.cancel() }
        let newer = try await localID()
        #expect(newer != id)
        try await result(f.agentLease(["promote", id]), 1)
        let entries = try await queue(f)
        #expect(entries.last?.id == newer && entries.last?.isPromoted == false)
        second.cancel()
        await #expect(throws: CancellationError.self) { try await second.value.release() }
    }

    @Test("Run Next stays behind a pending pause and cannot promote the pause itself")
    func runNextPause() async throws {
        let f = try CLIFixture()
        defer { f.remove() }
        let owner = try await hold(f, ["--kind", "compile"])
        defer { terminate(owner.process) }
        let pause = try f.agentLease(["pause"])
        defer { terminate(pause.process) }
        let paused = try await waiting(pause, in: f)
        let waiter = try f.agentLease(["exec", "--kind", "test", "--", "/usr/bin/true"])
        defer { terminate(waiter.process) }
        let waiting = try await waiting(waiter, in: f)
        try await result(f.agentLease(["promote", try #require(paused.id)]), 1)
        try await result(f.agentLease(["promote", try #require(waiting.id)]))
        let entries = try await queue(f)
        #expect(entries.map(\.isPause) == [true, false])
        #expect(entries.map(\.isPromoted) == [false, true])
        try createMarker(f.parent.appendingPathComponent("release"))
        try await result(owner)
        let until = ContinuousClock.now + .seconds(2)
        while live(f).contains(where: { $0.isPause == true }), ContinuousClock.now < until {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await queue(f).map(\.id) == [waiting.id])
        #expect(waiter.process.isRunning)
        try await result(f.agentLease(["resume"]))
        try await result(pause)
        try await result(waiter)
    }

    @Test("A partial promoted set reserves its remaining names against high work until stopped, cancelled or killed",
          arguments: [false, true])
    func runNextPartial(killWaiter: Bool) async throws {
        let f = try CLIFixture()
        defer { f.remove() }
        let owner = try await hold(f, ["--resource", "b"])
        defer { terminate(owner.process) }
        let waiter = try f.agentLease(["run", "--resource", "a", "--resource", "b", "--resource", "c",
                                       "--shared-resource", "d", "--label", "selected", "--", "/usr/bin/true"])
        defer { terminate(waiter.process) }
        let record = try await waiting(waiter, in: f, index: 1)
        let id = try #require(record.id)
        try await result(f.agentLease(["promote", id]))
        let now = ["exec", "--wait-seconds", "0", "--priority", "high"]
        let probe = now + ["--resource", "c", "--", "/usr/bin/true"]
        let blocked = try f.agentLease(probe)
        try await result(blocked, 75)
        #expect(blocked.errorText().contains("behind selected"))
        try await result(f.agentLease(now + ["--shared-resource", "d", "--", "/usr/bin/true"]))
        try await setStopped(waiter, true)
        try await result(f.agentLease(probe))
        try await result(f.agentLease(now + ["--resource", "a", "--", "/usr/bin/true"]), 75)
        try await setStopped(waiter, false)
        let high = try f.agentLease(["exec", "--resource", "c", "--priority", "high", "--", "/usr/bin/true"])
        defer { terminate(high.process) }
        try await waiting(high, in: f)
        if killWaiter { terminate(waiter.process) }
        else {
            waiter.process.terminate()
            try await result(waiter, 143)
        }
        try await result(high, timeout: .seconds(1))
        #expect(try await queue(f).isEmpty)
        try await result(f.agentLease(["promote", id]), 1)
    }
}

extension QueueTests {
    @Test("Run Next addresses a live runnable wait in exactly one registry and rejects unsafe control paths")
    func runNextSafety() async throws {
        let f = try CLIFixture()
        let other = try CLIFixture()
        defer { f.remove(); other.remove() }
        try await result(f.agentLease(["promote", "../not-an-id"]), 64)
        let owner = try await hold(f, ["--resource", "a"])
        defer { terminate(owner.process) }
        let waiter = try f.agentLease(["exec", "--resource", "a", "--", "/usr/bin/true"])
        defer { terminate(waiter.process) }
        let id = try #require(try await waiting(waiter, in: f).id)
        try await result(other.agentLease(["promote", id]), 1)
        let high = try f.agentLease(["exec", "--resource", "a", "--priority", "high", "--", "/usr/bin/true"])
        defer { terminate(high.process) }
        let highID = try #require(try await waiting(high, in: f).id)
        try await setStopped(high, true)
        let stopped = try await queue(f)
        #expect(stopped.map(\.id) == [id, highID])
        #expect(stopped.map(\.isStopped) == [false, true])
        try await result(f.agentLease(["promote", highID]), 1)
        try await setStopped(high, false)
        let control = f.stateRoot.appendingPathComponent("waits/.\(id).next")
        let unrelated = f.parent.appendingPathComponent("unrelated")
        try Data("keep".utf8).write(to: unrelated)
        try FileManager.default.createSymbolicLink(at: control, withDestinationURL: unrelated)
        try await result(f.agentLease(["promote", id]), 70)
        #expect(try Data(contentsOf: control) == Data("keep".utf8))
        try FileManager.default.removeItem(at: control)
        try Data("unrelated contents".utf8).write(to: control)
        try #require(chmod(control.path, 0o600) == 0)
        try await result(f.agentLease(["promote", id]), 70)
        #expect(try String(contentsOf: control, encoding: .utf8) == "unrelated contents")
        try FileManager.default.removeItem(at: control)
        // The private file alone never instructs the owner to promote.
        try Data().write(to: control)
        try #require(chmod(control.path, 0o600) == 0)
        try await Task.sleep(for: .milliseconds(210))
        #expect(try await queue(f).map(\.isPromoted) == [false, false])
        try await result(f.agentLease(["promote", id]))
        #expect(try await queue(f).map(\.id) == [id, highID])
        try await setStopped(waiter, true)
        try await result(f.agentLease(["promote", id]), 1)
        try await setStopped(waiter, false)
        try await result(f.agentLease(["promote", id]))
    }

    @Test("Promoting a queued task keeps the original timeout and expires with the request")
    func runNextTimeout() async throws {
        let f = try CLIFixture()
        defer { f.remove() }
        let owner = try await hold(f, ["--kind", "compile"])
        defer { terminate(owner.process) }
        let start = ContinuousClock.now
        let child = try f.agentLease(["exec", "--kind", "compile", "--wait-seconds", "1.5", "--", "/usr/bin/true"])
        defer { terminate(child.process) }
        let id = try #require(try await waiting(child, in: f).id)
        try await Task.sleep(for: .milliseconds(650))
        try await result(f.agentLease(["promote", id]))
        #expect(try await queue(f).first?.isPromoted == true)
        try await result(child, 75)
        #expect(ContinuousClock.now - start >= .milliseconds(1450))
        #expect(ContinuousClock.now - start < .seconds(2))
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.stateRoot.path + "/waits").isEmpty)
    }

    @Test("A high nested request only skips Run Next to break a dependency through two partial sets")
    func runNextCycle() async throws {
        let f = try CLIFixture()
        defer { f.remove() }
        let paths = try AgentLeasePaths.open(selectedRoot: f.stateRoot.path)
        let slot = try await acquire("c", paths: paths)
        defer { slot.release() }
        var children: [CLIProcess] = []
        defer { children.forEach { terminate($0.process) } }
        for (resource, blocked) in [("b", "c"), ("a", "b"), ("a", "z")] {
            let child = try f.agentLease(["exec", "--resource", resource, "--resource", blocked, "--", "/usr/bin/true"])
            children.append(child)
            let record = try await waiting(child, in: f, index: blocked == "z" ? 0 : 1)
            if blocked == "z" {
                try await result(f.agentLease(["promote", try #require(record.id)]))
            }
        }
        try await result(f.agentLease(["exec", "--priority", "high", "--resource", "z",
                                       "--wait-seconds", "0", "--", "/usr/bin/true"]), 75)
        try await acquire("z", paths: paths, seconds: 1, environment: [LeasePriority.environmentKey: "high"]).release()
        slot.release()
        for child in children { try await result(child) }
    }
}

extension QueueTests {
    enum Interruption: CaseIterable, Sendable {
        case requester, waiter, deadline
    }

    @Test("An unpublished promotion changes no rank and cannot outlive the requesting command",
          arguments: Interruption.allCases)
    func runNextSignalLifetime(_ interruption: Interruption) async throws {
        let f = try CLIFixture()
        defer { f.remove() }
        let owner = try await hold(f, ["--resource", "a"])
        defer { terminate(owner.process) }
        let child = try f.agentLease(["exec", "--resource", "a", "--resource", "z", "--", "/usr/bin/true"])
        defer { terminate(child.process) }
        let id = try #require(try await waiting(child, in: f).id)
        // Prevent the waiter's next O_EXCL publication without touching the live record.
        let temporary = f.stateRoot.appendingPathComponent("waits/.\(id).json.tmp")
        try Data().write(to: temporary)
        let signal = f.stateRoot.appendingPathComponent("waits/.\(id).next")
        let command = try f.agentLease(["promote", id])
        defer { terminate(command.process) }
        try await waitForMarker(signal, process: command)
        try await Task.sleep(for: .milliseconds(120))
        #expect(command.process.isRunning)
        #expect(try await queue(f).first?.isPromoted == false)
        let probe = ["exec", "--priority", "high", "--resource", "z", "--wait-seconds", "0", "--", "/usr/bin/true"]
        try await result(f.agentLease(probe))
        switch interruption {
        case .requester:
            terminate(command.process)
            #expect(FileManager.default.fileExists(atPath: signal.path))
        case .waiter:
            terminate(child.process)
            try await result(command, 1)
            #expect(!FileManager.default.fileExists(atPath: signal.path))
            return
        case .deadline:
            try await result(command, 70)
            #expect(command.errorText().contains("unknown"))
            #expect(!FileManager.default.fileExists(atPath: signal.path))
        }
        try FileManager.default.removeItem(at: temporary)
        try await Task.sleep(for: .milliseconds(175))
        #expect(try await queue(f).first?.isPromoted == false)
        try await result(f.agentLease(probe))
        try await result(f.agentLease(["promote", id]))
        try await result(f.agentLease(probe), 75)
        #expect(!FileManager.default.fileExists(atPath: signal.path))
    }
}

extension QueueTests {
    @Test("An apparent path through another waiter only justifies skipping Run Next if that prefix may be held",
          arguments: [false, true])
    func runNextUnreportedPrefix(held: Bool) async throws {
        let f = try CLIFixture()
        defer { f.remove() }
        let paths = try AgentLeasePaths.open(selectedRoot: f.stateRoot.path)
        let slot = try await acquire("h", paths: paths)
        defer { slot.release() }
        let independent = try await hold(f, ["--resource", "a"])
        defer { terminate(independent.process) }
        let middle = try f.agentLease(["exec", "--resource", "a", "--resource", "h", "--", "/usr/bin/true"])
        defer { terminate(middle.process) }
        let middleID = try #require(try await waiting(middle, in: f).id)
        if held {
            // The middle process owns a but cannot publish its progress to h.
            try Data().write(to: f.stateRoot.appendingPathComponent("waits/.\(middleID).json.tmp"))
            try createMarker(f.parent.appendingPathComponent("release"))
            try await result(independent)
            _ = try await waitForMetadata(at: f.lockPath(resource: "a"), coordinatorPID: middle.process.processIdentifier)
        }
        let selected = try f.agentLease(["exec", "--resource", "a", "--resource", "z", "--", "/usr/bin/true"])
        defer { terminate(selected.process) }
        let id = try #require(try await waiting(selected, in: f).id)
        try await result(f.agentLease(["promote", id]))
        #expect(live(f).first { $0.id == middleID }?.currentIndex == 0)
        if held {
            // The middle process must get h before the promoted process can get a.
            try await acquire("z", paths: paths, seconds: 1).release()
        } else {
            // Both processes are waiting on an independent owner of a.
            await #expect(throws: LeaseSetError.timedOut("z")) {
                try await acquire("z", paths: paths, seconds: 0)
            }
        }
    }
}
