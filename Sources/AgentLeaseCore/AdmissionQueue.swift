import Darwin
import Foundation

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

    func mayHold(_ resource: ResourceName) -> Bool {
        outerResources?.contains(resource.value) == true || outerLockFiles?.contains(resource.lockFileName) == true
    }

    func mayDepend(
        on other: WaitRecord, paths: AgentLeasePaths, inspected: inout [pid_t: OpenLeaseFiles]
    ) -> Bool {
        if currentIndex == 0, other.conflict(with: self) != nil { return true }
        for lease in resourceLeases {
            if other.mayHold(lease.resource) { return true }
            guard other.isPause != true,
                  let index = other.resourceLeases.firstIndex(where: { $0.resource == lease.resource }),
                  index < other.resourceLeases.count - 1 else { continue }
            if index < (other.currentIndex ?? 0) { return true }

            // An unsuccessful record refresh can hide an acquired prefix.
            // A matching pending descriptor with no held one is evidence
            // against that edge. Keep the conservative edge if uncertain.
            let pid = other.coordinatorPID
            if inspected[pid] == nil { inspected[pid] = OpenLeaseFiles(pid: pid, paths: paths) }
            let name = lease.resource.lockFileName
            guard let files = inspected[pid], files.pending.contains(name),
                  files.heldNames?.contains(name) != true else { return true }
        }
        return false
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
    private var lastFiles: [String]?
    private var stopStates: [pid_t: Bool] = [:]

    mutating func blocker(for request: WaitRecord, paths: AgentLeasePaths) -> QueueBlocker? {
        // SIGSTOP and SIGCONT change no directory timestamp. These PIDs
        // can only invalidate a decision. Yielding still requires a locked record.
        if stopStates.contains(where: { WaitProbe.isStopped($0.key) != $0.value }) {
            modified = nil
            probe = nil
        }
        let nested = request.outerResources?.isEmpty == false || request.outerLockFiles != nil
        if !nested, let probe, probe.canAdvance,
           let lease = probe.record.conflict(with: request) {
            return QueueBlocker(lease: lease, record: probe.record)
        }
        var status = stat()
        guard fstatat(paths.rootDirectoryDescriptor, WaitRecord.directoryName, &status, AT_SYMLINK_NOFOLLOW) == 0,
              status.st_mode & S_IFMT == S_IFDIR else { return nil }
        let now = DispatchTime.now().uptimeNanoseconds
        if let modified, lastHeld == request.outerResources, lastFiles == request.outerLockFiles,
           modified.tv_sec == status.st_mtimespec.tv_sec, modified.tv_nsec == status.st_mtimespec.tv_nsec,
           now - scanned < 500_000_000 {
            guard let probe else { return nil }
            if probe.canAdvance, let lease = probe.record.conflict(with: request) {
                return QueueBlocker(lease: lease, record: probe.record)
            }
        }
        probe = nil
        stopStates.removeAll(keepingCapacity: true)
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
                  let candidate = WaitProbe(directory: fd, name: name) else { continue }
            let contender = candidate.record.conflict(with: request) != nil
                && (probe.map { candidate.record.precedes($0.record) } ?? true)
            guard nested || contender else { continue }
            // A stopped request cannot take its turn or form a path
            // through another waiter's turn. Revisit both on SIGCONT.
            if WaitProbe.isStopped(candidate.record.coordinatorPID) == true {
                stopStates[candidate.record.coordinatorPID] = true
                continue
            }
            if nested { records.append(candidate.record) }
            if contender, hasExclusiveLock(candidate.descriptor) { probe = candidate }
        }
        lastHeld = request.outerResources
        lastFiles = request.outerLockFiles
        modified = status.st_mtimespec
        scanned = now
        guard let probe, let lease = probe.record.conflict(with: request) else { return nil }
        if nested, let visited = cycleDependencies(from: probe.record, through: records, backTo: request, paths: paths) {
            // Recheck the processes that justified this escape on every
            // retry without decoding all the records again.
            for pid in visited { stopStates[pid] = false }
            self.probe = nil
            return nil
        }
        return QueueBlocker(lease: lease, record: probe.record)
    }

    /// Follow both possible kernel and courtesy edges. An unrelated waiter
    /// on a busy worktree is no reason to bypass a queued performance test.
    private func cycleDependencies(
        from first: WaitRecord, through records: [WaitRecord], backTo request: WaitRecord,
        paths: AgentLeasePaths
    ) -> [pid_t]? {
        var inspected: [pid_t: OpenLeaseFiles] = [:]
        var visited: [pid_t] = []
        var frontier = [first]
        var remaining = records
        while let next = frontier.popLast() {
            visited.append(next.coordinatorPID)
            if next.resourceLeases.contains(where: { request.mayHold($0.resource) }) { return visited }
            remaining.removeAll { other in
                guard next.mayDepend(on: other, paths: paths, inspected: &inspected) else { return false }
                frontier.append(other)
                return true
            }
        }
        return nil
    }
}
