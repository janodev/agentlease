import Darwin
import Foundation
import Synchronization

/// Multiple independent sets in this process may hold the same shared resource.
struct RegistryIdentity: Hashable, Sendable {
    private static let counts = Mutex<[Self: [String: Int]]>([:])
    private let device: dev_t
    private let inode: ino_t

    init(_ paths: AgentLeasePaths) throws {
        var info = stat()
        guard fstat(paths.rootDirectoryDescriptor, &info) == 0 else {
            throw FileLockError.systemCall(operation: "fstat", resource: "registry", errorNumber: errno)
        }
        device = info.st_dev
        inode = info.st_ino
    }

    func inherited(in environment: [String: String]) -> Set<String> {
        guard let names = environment[ChildEnvironment.heldResourcesKey], !names.isEmpty else { return [] }
        var info = stat()
        if let root = environment[AgentLeasePaths.homeEnvironmentKey], root.hasPrefix("/"),
           stat(root, &info) == 0, info.st_dev != device || info.st_ino != inode {
            return []
        }
        // Older callers may provide the names alone. Err on the side of progress.
        return Set(names.split(separator: ",").map(String.init))
    }

    func track(_ names: [String], delta: Int) {
        Self.counts.withLock { counts in
            for name in names {
                counts[self, default: [:]][name, default: 0] += delta
                if counts[self]?[name] == 0 { counts[self]?[name] = nil }
            }
            if counts[self]?.isEmpty == true { counts[self] = nil }
        }
    }

    var held: Set<String> {
        Self.counts.withLock { counts in
            guard let names = counts[self]?.keys else { return [] }
            return Set(names)
        }
    }
}

private extension WaitRecord {
    /// The earlier request reserves one name among peers, its whole set across ranks.
    func conflict(with request: WaitRecord) -> ResourceLease? {
        guard precedes(request), id != nil, current != nil else { return nil }
        return request.resourceLeases.first { lease in
            resourceLeases.contains { other in
                (rank > request.rank || other == current) && lease.resource == other.resource
                    && (lease.mode == .exclusive || other.mode == .exclusive)
            }
        }
    }

    func mayDepend(on other: WaitRecord) -> Bool {
        // An unsuccessful refresh can understate progress. A legacy record
        // alone says nothing about a prefix, so use only its kernel evidence.
        let prefix = other.isPause == true || other.id == nil ? 0 : max(0, other.resourceLeases.count - 1)
        if resourceLeases.contains(where: { lease in
            other.outerResources?.contains(lease.resource.value) == true ||
                other.resourceLeases.prefix(prefix).contains { $0.resource == lease.resource }
        }) { return true }
        return currentIndex == 0 && other.conflict(with: self) != nil
    }
}

struct QueueBlocker {
    let lease: ResourceLease
    let record: WaitRecord
}

/// Cache one independent descriptor, never a positive liveness result.
struct AdmissionQueue {
    private var probe: WaitProbe?
    private var modified: timespec?
    private var scanned: UInt64 = 0
    private var lastHeld: [String]?

    mutating func blocker(for request: WaitRecord, paths: AgentLeasePaths) -> QueueBlocker? {
        let nested = request.outerResources?.isEmpty == false
        if !nested, let probe, hasExclusiveLock(probe.descriptor),
           let lease = probe.record.conflict(with: request) {
            return QueueBlocker(lease: lease, record: probe.record)
        }
        var status = stat()
        guard fstatat(paths.rootDirectoryDescriptor, WaitRecord.directoryName, &status, AT_SYMLINK_NOFOLLOW) == 0,
              status.st_mode & S_IFMT == S_IFDIR else { return nil }
        let now = DispatchTime.now().uptimeNanoseconds
        if let modified, lastHeld == request.outerResources,
           modified.tv_sec == status.st_mtimespec.tv_sec, modified.tv_nsec == status.st_mtimespec.tv_nsec,
           now - scanned < 500_000_000 {
            guard let probe else { return nil }
            if hasExclusiveLock(probe.descriptor), let lease = probe.record.conflict(with: request) {
                return QueueBlocker(lease: lease, record: probe.record)
            }
        }
        probe = nil
        modified = nil
        let fd = openat(paths.rootDirectoryDescriptor, WaitRecord.directoryName,
                        O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        guard let stream = fdopendir(fd) else { _ = close(fd); return nil }
        defer { closedir(stream) }
        var records: [WaitRecord] = []
        while let entry = readdir(stream) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) {
                String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
            }
            guard name.hasSuffix(".json"), name != (request.id ?? "") + ".json",
                  let candidate = WaitProbe(directory: fd, name: name, includeLegacy: nested) else { continue }
            if nested { records.append(candidate.record) }
            if candidate.record.conflict(with: request) != nil,
               probe.map({ candidate.record.precedes($0.record) }) ?? true {
                probe = candidate
            }
        }
        lastHeld = request.outerResources
        modified = status.st_mtimespec
        scanned = now
        guard let probe, let lease = probe.record.conflict(with: request) else { return nil }
        if nested, records.contains(where: { $0.id == nil }) {
            let names = Set(records.flatMap { $0.resourceLeases.map(\.resource) })
            for index in records.indices where records[index].id == nil {
                records[index].outerResources = records[index].legacyHoldings(paths: paths, candidates: names)
            }
        }
        if nested, closesCycle(from: probe.record, through: records, held: Set(request.outerResources ?? [])) {
            self.probe = nil
            return nil
        }
        return QueueBlocker(lease: lease, record: probe.record)
    }

    /// Follow both possible kernel and courtesy edges. An unrelated waiter
    /// on a busy worktree is no reason to bypass a queued performance test.
    private func closesCycle(from first: WaitRecord, through records: [WaitRecord], held: Set<String>) -> Bool {
        var frontier = [first]
        var remaining = records
        while let next = frontier.popLast() {
            if next.resourceLeases.contains(where: { held.contains($0.resource.value) }) { return true }
            remaining.removeAll { other in
                guard next.mayDepend(on: other) else { return false }
                frontier.append(other)
                return true
            }
        }
        return false
    }
}

private extension WaitRecord {
    /// An older caller may have entered this request with an earlier set or
    /// inherited leases. The legacy PID is only a lookup key for open files.
    /// No PID, descriptor flag or old JSON ever grants a place in the queue.
    func legacyHoldings(paths: AgentLeasePaths, candidates: Set<ResourceName>) -> [String] {
        let stride = MemoryLayout<proc_fdinfo>.stride
        let size = proc_pidinfo(coordinatorPID, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return [] }
        var files = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride + 32)
        let bytes = proc_pidinfo(coordinatorPID, PROC_PIDLISTFDS, 0, &files, Int32(files.count * stride))
        guard bytes > 0 else { return [] }
        let directory = paths.rootPath + "/locks/"
        var held = Set<String>()
        var pending = Set<String>()
        for file in files.prefix(Int(bytes) / stride) where file.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var info = vnode_fdinfowithpath()
            let count = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            guard proc_pidfdinfo(coordinatorPID, file.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, count) == count else { continue }
            let path = withUnsafeBytes(of: &info.pvip.vip_path) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            guard path.hasPrefix(directory) else { continue }
            let name = String(path.dropFirst(directory.count))
            // Darwin FWASLOCKED, also used by the viewer. Resource descriptions
            // are closed on release, so a still-open flagged FD may block us.
            if info.pfi.fi_openflags & 0x4000 != 0 { held.insert(name) }
            else { pending.insert(name) }
        }
        guard resourceLeases.contains(where: { pending.contains($0.resource.lockFileName) }) else { return [] }
        return candidates.filter { held.contains($0.lockFileName) }.map(\.value)
    }
}
