import AgentLeaseCore
import Darwin
import Foundation
import Testing

extension QueueTests {
    private func lockControlFile(_ path: String) throws -> Int32 {
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        try #require(fd >= 0)
        try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
        return fd
    }

    private func writeID(_ token: String, to fd: Int32, offset: off_t) throws {
        let count = token.withCString { pwrite(fd, $0, 36, offset) }
        try #require(count == 36)
    }

    private func waitForRequest(_ token: String, from resume: CLIProcess, in fd: Int32) async throws {
        let end = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < end, resume.process.isRunning {
            var bytes = [UInt8](repeating: 0, count: 36)
            if pread(fd, &bytes, 36, 36) == 36, String(decoding: bytes, as: UTF8.self) == token { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw CLITestError.markerTimeout("resume request for active session")
    }

    @Test("Resume waits for publication under the control lock, including after a crash",
          arguments: [false, true])
    func pauseBeginning(stale: Bool) async throws {
        let f = try CLIFixture()
        defer { f.remove() }
        let paths = try AgentLeasePaths.open(selectedRoot: f.stateRoot.path)
        let path = paths.rootPath + "/.pause.lock"
        if stale {
            let previous = try f.agentLease(["pause"])
            defer { terminate(previous.process) }
            let end = ContinuousClock.now + .seconds(2)
            while PauseSession.activeID(stateRoot: paths.rootPath) == nil, ContinuousClock.now < end {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(PauseSession.activeID(stateRoot: paths.rootPath) != nil)
            terminate(previous.process)
        }
        // Stand in for a new pause between winning the flock and publishing its UUID.
        let control = try lockControlFile(path)
        defer { _ = close(control) }
        #expect(PauseSession.activeID(stateRoot: paths.rootPath) == nil)
        let resume = try f.agentLease(["resume"])
        defer { terminate(resume.process) }
        // Wait until resume has opened the control inode. A reader that exits
        // early or writes a stale cancellation must not satisfy the test.
        let end = ContinuousClock.now + .seconds(2)
        var seen = false
        while resume.process.isRunning, ContinuousClock.now < end, !seen {
            for fd: Int32 in 3..<64 {
                var info = vnode_fdinfowithpath()
                let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
                guard proc_pidfdinfo(resume.process.processIdentifier, fd, PROC_PIDFDVNODEPATHINFO,
                                     &info, size) == size else { continue }
                seen = withUnsafeBytes(of: &info.pvip.vip_path) {
                    String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) == path
                }
                if seen { break }
            }
            if !seen { try await Task.sleep(for: .milliseconds(5)) }
        }
        try #require(seen)
        var byte: UInt8 = 0
        #expect(pread(control, &byte, 1, 36) == 0)
        let current = UUID().uuidString
        try writeID(current, to: control, offset: 0)
        #expect(PauseSession.activeID(stateRoot: paths.rootPath) == nil)
        let ready = try lockControlFile(paths.rootPath + "/.pause.ready")
        defer { _ = close(ready) }
        #expect(PauseSession.activeID(stateRoot: paths.rootPath) == current)
        try await waitForRequest(current, from: resume, in: control)
        try #require(flock(ready, LOCK_UN) == 0)
        try #require(flock(control, LOCK_UN) == 0)
        try await result(resume)
        #expect(resume.errorText().contains("resumed"))
    }

    @Test("A delayed stale request cannot erase the current resume while a quiet pause is stopped")
    func staleResume() async throws {
        let f = try CLIFixture()
        defer { f.remove() }
        let pause = try f.agentLease(["pause"])
        defer { terminate(pause.process) }
        let end = ContinuousClock.now + .seconds(2)
        let lock = try f.lockPath(resource: "host:test")
        while ContinuousClock.now < end {
            if let data = try? Data(contentsOf: lock),
               let metadata = try? JSONDecoder().decode(LockMetadata.self, from: data),
               metadata.label == "Pause" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let metadata = try JSONDecoder().decode(LockMetadata.self, from: Data(contentsOf: lock))
        let session = try #require(PauseSession.activeID(stateRoot: f.stateRoot.path))
        try #require(metadata.runID == session)
        try await setStopped(pause, true)
        try await result(f.agentLease(["pause"]), 1)
        #expect(PauseSession.activeID(stateRoot: f.stateRoot.path) == session)
        let control = open(f.stateRoot.path + "/.pause.lock", O_RDWR | O_CLOEXEC)
        try #require(control >= 0)
        defer { _ = close(control) }
        let resume = try f.agentLease(["resume"])
        defer { terminate(resume.process) }
        try await waitForRequest(session, from: resume, in: control)
        // Force the last write of a slow resume that read a previous session.
        try writeID(UUID().uuidString, to: control, offset: 36)
        try await waitForRequest(session, from: resume, in: control)
        let probe = ["exec", "--kind", "test", "--wait-seconds", "0", "--", "/usr/bin/true"]
        try await result(f.agentLease(probe), 75)
        try #require(kill(pause.process.processIdentifier, SIGCONT) == 0)
        try await result(resume)
        try await result(pause)
        var byte: UInt8 = 0
        #expect(pread(control, &byte, 1, 0) == 0)
        try await result(f.agentLease(probe))
    }
}
