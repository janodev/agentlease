import Darwin
import Foundation

/// A command addresses exactly one acquisition. Only its coordinator ever
/// changes the wait record. No command opens a resource file.
package enum QueueControl {
    package enum Promotion {
        case promoted
        case notWaiting
        case stopped
        case pause
    }

    package static func entries(paths: AgentLeasePaths) throws -> [(record: WaitRecord, stopped: Bool)] {
        let claim = try RegistryGate.shared(paths: paths)
        defer { claim.release() }
        guard let directory = try existingWaits(paths) else { return [] }
        guard let stream = fdopendir(directory) else {
            let code = errno
            _ = close(directory)
            throw failure("open queue", code)
        }
        defer { closedir(stream) }
        var entries: [(record: WaitRecord, stopped: Bool)] = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                if errno != 0 { throw failure("read queue", errno) }
                break
            }
            let name = withUnsafeBytes(of: entry.pointee.d_name) {
                String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
            }
            guard name.hasSuffix(".json"), let probe = WaitProbe(directory: directory, name: name) else { continue }
            let stopped = WaitProbe.isStopped(probe.record.coordinatorPID) == true
            if hasExclusiveLock(probe.descriptor) { entries.append((probe.record, stopped)) }
        }
        return entries.sorted {
            if $0.stopped != $1.stopped { return !$0.stopped }
            return $0.record.precedes($1.record)
        }
    }

    package static func promote(_ id: UUID, paths: AgentLeasePaths) async throws -> Promotion {
        let claim = try RegistryGate.shared(paths: paths)
        defer { claim.release() }
        guard let directory = try existingWaits(paths) else { return .notWaiting }
        defer { _ = close(directory) }
        let name = id.uuidString + ".json"
        let deadline = ContinuousClock.now + .seconds(2)
        var signal: PromotionRequest?
        defer { signal?.remove() }

        while true {
            try Task.checkCancellation()
            if signal?.acknowledged == true { return .promoted }
            // A rename can invalidate the first probe. Also check the
            // acknowledgement after a fast acquisition removes the wait.
            guard let probe = WaitProbe(directory: directory, name: name)
                    ?? WaitProbe(directory: directory, name: name) else {
                return signal?.acknowledged == true ? .promoted : .notWaiting
            }
            if probe.record.isPause == true { return .pause }
            if signal == nil, WaitProbe.isStopped(probe.record.coordinatorPID) == true { return .stopped }
            if probe.record.isPromoted { return .promoted }
            guard ContinuousClock.now < deadline else {
                throw AgentLeaseFailure(kind: .stateIO, operation: "promote",
                                        message: "no acknowledgement from the waiter, promotion status unknown")
            }
            if signal == nil, let claimed = try PromotionRequest.claim(
                directory: directory, name: PromotionRequest.name(for: id.uuidString)
            ) {
                signal = claimed
                continue  // Recheck the target after claiming the control file.
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private static func existingWaits(_ paths: AgentLeasePaths) throws -> Int32? {
        var info = stat()
        if fstatat(paths.rootDirectoryDescriptor, WaitRecord.directoryName, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return nil }
            throw failure("inspect queue", errno)
        }
        return try paths.openWaitsDirectory()
    }

    fileprivate static func failure(_ operation: String, _ code: Int32) -> AgentLeaseFailure {
        AgentLeaseFailure(kind: .stateIO, operation: operation, errorNumber: code,
                          message: AgentLeaseFailure.systemMessage(for: code))
    }
}

/// The command locks an empty, private file. Only the waiter writes the
/// acknowledgement byte, after publishing its new rank. Only the command
/// removes the file. A killed command leaves no live request.
final class PromotionRequest {
    private let directory: Int32
    private let name: String
    private let descriptor: Int32

    static func name(for id: String) -> String { ".\(id).next" }

    private init(directory: Int32, name: String, descriptor: Int32) {
        self.directory = directory
        self.name = name
        self.descriptor = descriptor
    }

    deinit { _ = close(descriptor) }

    var acknowledged: Bool {
        var byte: UInt8 = 0
        return pread(descriptor, &byte, 1, 0) == 1 && byte == 1
    }

    private func validate(empty: Bool) throws {
        try SafeStateFile.validate(descriptor, directory: directory, name: name)
        var info = stat()
        guard fstat(descriptor, &info) == 0,
              info.st_size == 0 || (!empty && info.st_size == 1 && acknowledged) else {
            throw AgentLeaseFailure(kind: .unsafeState, operation: "promote",
                                    message: "unexpected promotion file contents")
        }
    }

    func acknowledge() {
        // The waiter can acquire and remove its JSON before the command
        // polls again. Leave evidence on the command's own open inode.
        guard (try? validate(empty: true)) != nil, hasExclusiveLock(descriptor) else { return }
        var byte: UInt8 = 1
        while pwrite(descriptor, &byte, 1, 0) < 0 && errno == EINTR {}
    }

    func remove() {
        guard (try? validate(empty: false)) != nil else { return }
        _ = unlinkat(directory, name, 0)
    }

    static func claim(directory: Int32, name: String) throws -> PromotionRequest? {
        let flags = O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
        var fd = openat(directory, name, flags | O_CREAT | O_EXCL, 0o600)
        if fd >= 0 {
            guard fchmod(fd, 0o600) == 0 else {
                let code = errno
                _ = close(fd)
                throw QueueControl.failure("chmod promotion request", code)
            }
        } else if errno == EEXIST {
            fd = openat(directory, name, flags)
            if fd < 0 && errno == ENOENT { return nil }
        }
        guard fd >= 0 else { throw QueueControl.failure("open promotion request", errno) }
        let request = PromotionRequest(directory: directory, name: name, descriptor: fd)
        do {
            try request.validate(empty: true)
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                if errno == EWOULDBLOCK { return nil }
                throw QueueControl.failure("lock promotion request", errno)
            }
            // The target may have already written its acknowledgement.
            try request.validate(empty: false)
        } catch {
            // A concurrent promoter can be acknowledged or retire its
            // signal while this command opens it. Read the live rank again.
            var info = stat()
            if fstat(fd, &info) == 0, info.st_nlink == 0 { return nil }
            if hasExclusiveLock(fd), request.acknowledged { return nil }
            throw error
        }
        return request
    }

    static func pending(directory: Int32, name: String) -> PromotionRequest? {
        var info = stat()
        guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_size == 0 else { return nil }
        let fd = openat(directory, name, O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let request = PromotionRequest(directory: directory, name: name, descriptor: fd)
        guard (try? request.validate(empty: true)) != nil, hasExclusiveLock(fd) else { return nil }
        return request
    }
}
