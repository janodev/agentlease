import Darwin
import Foundation

/// A permanent control inode. The first 36 bytes identify this session. A
/// resume copies that UUID to the second slot, so a late write cannot stop
/// the next pause. Neither slot is evidence of ownership without the flock.
public final class PauseSession: Sendable {
    /// A UI can restrict resume to the session its button represented.
    public static let resumeSessionKey = "AGENTLEASE_RESUME_SESSION"
    private static let name = ".pause.lock"
    // Only the elected owner may publish readiness. A stopped duplicate
    // cannot hide an existing session, and a crash drops both locks.
    private static let readyName = ".pause.ready"
    private static let width = 36
    private let descriptor: Int32
    private let readiness: Int32
    private let token: String

    private static func openControl(_ paths: AgentLeasePaths, name: String) throws -> Int32 {
        let root = paths.rootDirectoryDescriptor
        let flags = O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
        var fd = openat(root, name, flags | O_CREAT | O_EXCL, 0o600)
        if fd >= 0 {
            _ = fchmod(fd, 0o600)
        } else if errno == EEXIST {
            fd = openat(root, name, flags)
        }
        guard fd >= 0 else { throw failure("open pause control") }
        do {
            try SafeStateFile.validate(fd, directory: root, name: name)
            return fd
        } catch {
            _ = close(fd)
            throw error
        }
    }

    private static func failure(_ operation: String, code: Int32 = errno) -> AgentLeaseFailure {
        AgentLeaseFailure(kind: .stateIO, operation: operation, errorNumber: code,
                          message: AgentLeaseFailure.systemMessage(for: code))
    }

    private static func readToken(_ fd: Int32, at offset: off_t) throws -> String? {
        var bytes = [UInt8](repeating: 0, count: width)
        let count = pread(fd, &bytes, width, offset)
        guard count >= 0 else { throw failure("read pause control") }
        guard count == width else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func writeToken(_ value: String, to fd: Int32, at offset: off_t) throws {
        guard value.utf8.count == width, value.withCString({ pwrite(fd, $0, width, offset) }) == width else {
            throw failure("write pause control")
        }
    }

    private static func claim(_ paths: AgentLeasePaths, name: String) throws -> Int32? {
        let fd = try openControl(paths, name: name)
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            _ = close(fd)
            if code == EWOULDBLOCK { return nil }
            throw Self.failure("lock pause control", code: code)
        }
        return fd
    }

    package init?(paths: AgentLeasePaths) throws {
        guard let fd = try Self.claim(paths, name: Self.name) else { return nil }
        token = UUID().uuidString
        do {
            guard ftruncate(fd, 0) == 0 else { throw Self.failure("reset pause control") }
            try Self.writeToken(token, to: fd, at: 0)
            guard let ready = try Self.claim(paths, name: Self.readyName) else {
                throw Self.failure("publish pause session", code: EWOULDBLOCK)
            }
            readiness = ready
        } catch {
            _ = close(fd)
            throw error
        }
        descriptor = fd
    }

    deinit {
        _ = close(readiness)
        _ = ftruncate(descriptor, 0)
        _ = close(descriptor)
    }

    /// Check publication between two reads. If a replacement finished
    /// starting after the first read, its token must differ.
    private static func publishedID(_ fd: Int32, ready: Int32) throws -> String? {
        guard hasExclusiveLock(fd), let id = try readToken(fd, at: 0),
              UUID(uuidString: id) != nil, hasExclusiveLock(ready),
              try readToken(fd, at: 0) == id, hasExclusiveLock(fd) else { return nil }
        return id
    }

    /// The viewer probes both inodes read-only. The UUID is also the pause run ID.
    public static func activeID(stateRoot: String) -> String? {
        let flags = O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
        let fd = open(stateRoot + "/" + name, flags)
        guard fd >= 0 else { return nil }
        defer { _ = close(fd) }
        let ready = open(stateRoot + "/" + readyName, flags)
        guard ready >= 0 else { return nil }
        defer { _ = close(ready) }
        return try? publishedID(fd, ready: ready)
    }

    package static func resume(paths: AgentLeasePaths, expected: String?) async throws -> Bool {
        let ready = try openControl(paths, name: readyName)
        defer { _ = close(ready) }
        let fd = try openControl(paths, name: name)
        defer { _ = close(fd) }
        let deadline = ContinuousClock.now + .seconds(5)
        var requested: String?
        while true {
            try Task.checkCancellation()
            if requested == nil {
                if let active = try publishedID(fd, ready: ready) {
                    if let expected, expected != active { return false }
                    requested = active
                } else if !hasExclusiveLock(fd) {
                    return false
                }
            }
            if let requested {
                guard hasExclusiveLock(fd), try readToken(fd, at: 0) == requested else { return true }
                // A slow writer from an older session may still overwrite
                // this slot. Repair it, never retarget a newer session.
                if try readToken(fd, at: off_t(width)) != requested {
                    try writeToken(requested, to: fd, at: off_t(width))
                }
            }
            guard ContinuousClock.now < deadline else {
                throw AgentLeaseFailure(kind: .stateIO, operation: "resume",
                                        message: "pause has not yet released its leases (use fg to continue a stopped pause)")
            }
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    package func awaitResume() async throws {
        while try Self.readToken(descriptor, at: off_t(Self.width)) != token {
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    /// This union is never exported as a child manifest and may exceed the size
    /// of any individual kind. Quiet requires every exclusive flock at once.
    package func hold(
        paths: AgentLeasePaths, policy: LeasePolicy, report: @Sendable (String) -> Void
    ) async throws {
        let leases = try policy.resources.sorted().map {
            ResourceLease(resource: try ResourceName($0), mode: .exclusive)
        }
        let admission = try await RegistryGate.shared(paths: paths, waitSeconds: nil)
        defer { admission.release() }
        var request = WaitRecord(leases: leases, priority: .high, pause: true)
        request.id = token
        request.label = "Pause"
        guard let wait = PublishedWait(request, paths: paths) else {
            throw Self.failure("publish pause")
        }
        defer { wait.remove() }
        var locks = try leases.map { try FileLock(resource: $0.resource, paths: paths) }
        defer { for lock in locks.reversed() { lock.release() } }
        var previous: [Int] = []
        while true {
            try Task.checkCancellation()
            var busy = locks.indices.filter { locks[$0].hasConflictingLock }
            if busy.isEmpty {
                for index in locks.indices where try !locks[index].tryAcquire() {
                    // A client won the race after inspection. Never sleep while
                    // holding a prefix that a draining nested client might need.
                    busy = [index]
                    for held in 0..<index {
                        locks[held].release()
                        locks[held] = try FileLock(resource: leases[held].resource, paths: paths)
                    }
                    break
                }
            }
            guard let first = busy.first else { break }
            if busy != previous {
                request.currentIndex = first
                if wait.update(request) { previous = busy }
                report("still waiting for " + busy.map { leases[$0].resource.value }.joined(separator: ", "))
            }
            try await Task.sleep(for: .milliseconds(75))
        }
        wait.remove()
        admission.release()
        let acquired = RunRecord.timestamp()
        for lock in locks {
            let metadata = LockMetadata(resourceName: lock.resource.value, leaseMode: .exclusive, runID: token,
                                        coordinatorPID: getpid(), childPID: nil, mode: .run, state: .acquired,
                                        label: "Pause", bead: nil, acquiredAt: acquired)
            try? lock.writeMetadata(JSONEncoder().encode(metadata))
        }
        report("paused — the Mac is quiet")
        while true { try await Task.sleep(for: .seconds(3600)) }
    }
}
