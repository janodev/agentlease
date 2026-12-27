import Darwin
import Foundation
import Synchronization

public enum LeaseSetError: Error, Equatable, Sendable {
    case invalidWaitSeconds(Double)
    case resourceLimit(requested: Int, softLimit: UInt64)
    case timedOut(String)

    public var failure: AgentLeaseFailure {
        switch self {
        case .invalidWaitSeconds:
            AgentLeaseFailure(
                kind: .internal,
                operation: "validateWaitSeconds",
                message: "wait duration must be finite and nonnegative"
            )
        case .resourceLimit(let requested, let softLimit):
            AgentLeaseFailure(
                kind: .resourceLimit,
                operation: "getrlimit",
                message: "\(requested) resources do not fit under descriptor limit \(softLimit)"
            )
        case .timedOut(let resource):
            AgentLeaseFailure(
                kind: .acquisitionTimeout,
                operation: "flock",
                resource: resource,
                message: "timed out waiting for the resource"
            )
        }
    }
}

public struct MetadataWriteIssue: Equatable, Sendable {
    public let failure: AgentLeaseFailure
    public let resource: String

    public init(resource: String, failure: AgentLeaseFailure) {
        self.resource = resource
        self.failure = failure
    }
}

public final class LeaseSet: Sendable {
    /// `FileLock` values become reachable only through `Mutex` after initialization.
    /// No unprotected aliases escape this state container.
    private struct State: @unchecked Sendable {
        var locks: [FileLock]
        var metadataWriteIssues: [MetadataWriteIssue]
    }

    private let state: Mutex<State>
    private let registry: RegistryIdentity

    private init(locks: [FileLock], metadataWriteIssues: [MetadataWriteIssue], registry: RegistryIdentity) {
        self.registry = registry
        registry.track(locks.map { $0.resource.value }, delta: 1)
        state = Mutex(State(locks: locks, metadataWriteIssues: metadataWriteIssues))
    }

    deinit {
        release()
    }

    public var inheritedDescriptors: [Int32] {
        state.withLock { $0.locks.compactMap(\.inheritedDescriptor) }
    }

    public var inheritedLeaseDescriptors: [InheritedLeaseDescriptor] {
        state.withLock { state in
            state.locks.compactMap { lock in
                guard let descriptor = lock.inheritedDescriptor else { return nil }
                return InheritedLeaseDescriptor(
                    resource: lock.resource.value,
                    mode: lock.mode,
                    descriptor: descriptor,
                    path: lock.persistentPath
                )
            }
        }
    }

    public var metadataWriteIssues: [MetadataWriteIssue] {
        state.withLock { $0.metadataWriteIssues }
    }

    public var resources: [ResourceName] {
        state.withLock { $0.locks.map(\.resource) }
    }

    public var leases: [ResourceLease] {
        state.withLock { state in
            state.locks.map { ResourceLease(resource: $0.resource, mode: $0.mode) }
        }
    }

    public static func acquire(
        _ resources: ResourceSet,
        paths: AgentLeasePaths,
        waitSeconds: Double?,
        priority: LeasePriority? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        initialMetadata: @Sendable (ResourceLease) -> LockMetadata,
        onContention: @Sendable (ResourceLease, BoundedMetadataRead) -> Void = { _, _ in }
    ) async throws -> LeaseSet {
        try await acquireInternal(
            resources,
            paths: paths,
            waitSeconds: waitSeconds,
            priority: priority,
            environment: environment,
            initialMetadata: initialMetadata,
            metadataWriteFailure: nil,
            onContention: onContention
        )
    }

    static func acquire(
        _ resources: ResourceSet,
        paths: AgentLeasePaths,
        waitSeconds: Double?,
        initialMetadata: @Sendable (ResourceLease) -> LockMetadata,
        metadataWriteFailure: FileLockError,
        onContention: @Sendable (ResourceLease, BoundedMetadataRead) -> Void = { _, _ in }
    ) async throws -> LeaseSet {
        try await acquireInternal(
            resources,
            paths: paths,
            waitSeconds: waitSeconds,
            initialMetadata: initialMetadata,
            metadataWriteFailure: metadataWriteFailure,
            onContention: onContention
        )
    }

    private static func acquireInternal(
        _ resources: ResourceSet,
        paths: AgentLeasePaths,
        waitSeconds: Double?,
        priority: LeasePriority? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        initialMetadata: @Sendable (ResourceLease) -> LockMetadata,
        metadataWriteFailure: FileLockError?,
        onContention: @Sendable (ResourceLease, BoundedMetadataRead) -> Void
    ) async throws -> LeaseSet {
        if let waitSeconds,
           !waitSeconds.isFinite || waitSeconds < 0 {
            throw LeaseSetError.invalidWaitSeconds(waitSeconds)
        }
        let priority = try priority ?? LeasePriority.resolve(environment: environment, fallback: resources.priority)
        let registry = try RegistryIdentity(paths)
        let inherited = registry.inherited(in: environment)
        try checkDescriptorLimit(resourceCount: resources.resources.count)
        let deadline = MonotonicDeadline(waitSeconds: waitSeconds)
        let admission = try await RegistryGate.shared(paths: paths, waitSeconds: waitSeconds)
        defer { admission.release() }

        // Snapshot before opening this request's own files. Later local
        // acquisitions are tracked by the registry on every retry.
        let openFiles = OpenLeaseFiles(pid: getpid(), paths: paths)
        var openedLocks: [FileLock] = []
        do {
            for lease in resources.leases {
                openedLocks.append(
                    try FileLock(
                        resource: lease.resource,
                        mode: lease.mode,
                        paths: paths,
                        metadataWriteFailure: metadataWriteFailure
                    )
                )
            }
        } catch {
            for lock in openedLocks.reversed() {
                lock.release()
            }
            throw error
        }

        var acquiredCount = 0
        var metadataIssues: [MetadataWriteIssue] = []
        var didReportContention = false
        var didReportQueue = false
        var waitingFor = resources.leases[0]
        var queue = AdmissionQueue()
        var request = WaitRecord(leases: resources.leases, priority: priority)
        var wait: PublishedWait?
        var published: WaitRecord?
        // This runs before the registry claim is released, so cleanup never meets a live record.
        defer { wait?.remove() }
        do {
            for lock in openedLocks {
                waitingFor = resources.leases[acquiredCount]
                var attempts = 0
                while true {
                    try Task.checkCancellation()
                    if deadline.expiredBeforeAttempt(attempts: attempts) {
                        throw LeaseSetError.timedOut(waitingFor.resource.value)
                    }
                    var blocker: QueueBlocker?
                    // Even a partial request can become the middle of a
                    // dependency chain when another set in this process changes.
                    request.outerResources = registry.held.union(inherited).sorted()
                    request.outerLockFiles = openFiles.stillHeld(in: paths)
                    request.currentIndex = acquiredCount
                    if let promoted = wait?.promoteIfRequested(request) {
                        request = promoted
                        published = promoted
                        queue = AdmissionQueue()
                    }
                    if acquiredCount == 0 {
                        blocker = queue.blocker(for: request, paths: paths)
                    }
                    try Task.checkCancellation()
                    if deadline.expiredBeforeAttempt(attempts: attempts) {
                        throw LeaseSetError.timedOut(blocker?.lease.resource.value ?? waitingFor.resource.value)
                    }
                    attempts += 1
                    if try blocker == nil && lock.tryAcquire() {
                        acquiredCount += 1
                        let resourceLease = ResourceLease(
                            resource: lock.resource,
                            mode: lock.mode
                        )
                        // Shared holders must not race by truncating and rewriting one
                        // common diagnostic payload. Their mode remains in the run
                        // record and inherited descriptor manifest.
                        if lock.mode == .exclusive,
                           let issue = writeMetadata(initialMetadata(resourceLease), to: lock) {
                            metadataIssues.append(issue)
                        }
                        break
                    }

                    let contested = blocker?.lease ?? resources.leases[acquiredCount]
                    waitingFor = contested
                    if !didReportContention || (blocker != nil && !didReportQueue) {
                        didReportContention = true
                        didReportQueue = blocker != nil
                        onContention(contested, blocker.map { .queued($0.record) } ?? lock.readMetadata())
                    }
                    guard let delay = deadline.pollingDelay(yielding: blocker != nil) else {
                        throw LeaseSetError.timedOut(contested.resource.value)
                    }
                    if wait == nil {
                        request.label = initialMetadata(contested).label.map {
                            AgentLeaseFailure.bounded($0, maximumUTF8Bytes: 256)
                        }
                        wait = PublishedWait(request, paths: paths)
                        if wait != nil { published = request }
                    } else if request != published, wait?.update(request) == true {
                        published = request
                    }
                    try await Task.sleep(for: delay)
                }
            }
            try Task.checkCancellation()
        } catch {
            for lock in openedLocks.prefix(acquiredCount).reversed() {
                lock.release()
            }
            for lock in openedLocks.dropFirst(acquiredCount) {
                lock.release()
            }
            throw error
        }

        return LeaseSet(locks: openedLocks, metadataWriteIssues: metadataIssues, registry: registry)
    }

    public func clearCloseOnExec() throws {
        try state.withLock { state in
            for lock in state.locks {
                try lock.clearCloseOnExec()
            }
        }
    }

    public func release() {
        state.withLock { state in
            for lock in state.locks.reversed() {
                lock.release()
            }
            registry.track(state.locks.map { $0.resource.value }, delta: -1)
            state.locks.removeAll(keepingCapacity: false)
        }
    }

    public func takeMetadataWriteIssues() -> [MetadataWriteIssue] {
        state.withLock { state in
            let issues = state.metadataWriteIssues
            state.metadataWriteIssues.removeAll(keepingCapacity: true)
            return issues
        }
    }

    public func updateMetadata(
        _ metadata: @Sendable (ResourceLease) -> LockMetadata
    ) {
        state.withLock { state in
            var transitionIssues: [MetadataWriteIssue] = []
            // Shared holders leave the common diagnostic file untouched.
            for lock in state.locks where lock.mode == .exclusive {
                let lease = ResourceLease(resource: lock.resource, mode: lock.mode)
                if let issue = Self.writeMetadata(metadata(lease), to: lock) {
                    transitionIssues.append(issue)
                }
            }
            state.metadataWriteIssues.append(contentsOf: transitionIssues)
        }
    }

    private static func checkDescriptorLimit(resourceCount: Int) throws {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else {
            throw FileLockError.systemCall(
                operation: "getrlimit",
                resource: "",
                errorNumber: errno
            )
        }
        let softLimit = UInt64(limit.rlim_cur)
        // Each preopened resource also retains a distinct registry claim until
        // acquisition. Include those transient descriptors and root bookkeeping.
        let minimumRequired = UInt64(FileLock.minimumOwnedDescriptor)
            + UInt64(resourceCount * 2) + 8
        guard softLimit >= minimumRequired else {
            throw LeaseSetError.resourceLimit(requested: resourceCount, softLimit: softLimit)
        }
    }

    private static func writeMetadata(
        _ metadata: LockMetadata,
        to lock: FileLock
    ) -> MetadataWriteIssue? {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try lock.writeMetadata(encoder.encode(metadata))
            return nil
        } catch let error as FileLockError {
            return MetadataWriteIssue(resource: lock.resource.value, failure: error.failure)
        } catch {
            return MetadataWriteIssue(
                resource: lock.resource.value,
                failure: AgentLeaseFailure(
                    kind: .lockIO,
                    operation: "encodeMetadata",
                    resource: lock.resource.value,
                    message: String(describing: error)
                )
            )
        }
    }
}

private struct MonotonicDeadline {
    private let deadlineNanoseconds: UInt64?
    private let zeroWait: Bool

    init(waitSeconds: Double?) {
        guard let waitSeconds else {
            deadlineNanoseconds = nil
            zeroWait = false
            return
        }

        zeroWait = waitSeconds == 0
        let now = DispatchTime.now().uptimeNanoseconds
        let maximumDelta = UInt64.max - now
        let requestedNanoseconds = waitSeconds * 1_000_000_000
        let delta = requestedNanoseconds >= Double(maximumDelta)
            ? maximumDelta
            : UInt64(requestedNanoseconds)
        deadlineNanoseconds = now + delta
    }

    func pollingDelay(yielding: Bool) -> Duration? {
        let interval: UInt64 = yielding ? 75_000_000 : 25_000_000
        if zeroWait { return nil }
        guard let remainingNanoseconds else {
            return .nanoseconds(Int64(interval))
        }
        guard remainingNanoseconds > 0 else { return nil }
        return .nanoseconds(Int64(min(interval, remainingNanoseconds)))
    }

    func expiredBeforeAttempt(attempts: Int) -> Bool {
        if zeroWait {
            return attempts > 0
        }
        guard let remainingNanoseconds else { return false }
        return remainingNanoseconds == 0
    }

    private var remainingNanoseconds: UInt64? {
        guard let deadlineNanoseconds else { return nil }
        let now = DispatchTime.now().uptimeNanoseconds
        return now >= deadlineNanoseconds ? 0 : deadlineNanoseconds - now
    }
}
