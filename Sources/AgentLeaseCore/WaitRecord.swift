import Darwin
import Foundation

/// Schema 2 always includes promotion state. An unlocked record is diagnostic only.
public struct WaitRecord: Codable, Equatable, Sendable {
    public static let directoryName = "waits"
    public static let currentSchemaVersion = 2
    static let maximumBytes = 1_048_576

    public let schemaVersion: Int
    public let coordinatorPID: Int32
    public let resourceLeases: [ResourceLease]
    public let startedAt: String
    public internal(set) var priority: LeasePriority?
    public internal(set) var isPause: Bool?
    /// A one-time choice made while waiting. The original priority and ticket never change.
    public internal(set) var isPromoted = false
    public internal(set) var ticket: UInt64?
    public internal(set) var id: String?
    public internal(set) var label: String?
    public internal(set) var currentIndex: Int?
    public internal(set) var outerResources: [String]?
    // Inherited descriptors may outlive their manifest. Shared holders
    // leave no name in metadata, so compare the lock filenames directly.
    var outerLockFiles: [String]?

    public init(
        schemaVersion: Int = WaitRecord.currentSchemaVersion,
        coordinatorPID: Int32,
        resourceLeases: [ResourceLease],
        startedAt: String
    ) {
        self.schemaVersion = schemaVersion
        self.coordinatorPID = coordinatorPID
        self.resourceLeases = resourceLeases
        self.startedAt = startedAt
    }

    init(leases: [ResourceLease], priority: LeasePriority, pause: Bool = false) {
        self.init(coordinatorPID: getpid(), resourceLeases: leases, startedAt: RunRecord.timestamp())
        self.ticket = DispatchTime.now().uptimeNanoseconds
        self.id = UUID().uuidString
        self.priority = priority
        self.isPause = pause
        self.currentIndex = 0
    }

    public var current: ResourceLease? {
        guard let currentIndex, resourceLeases.indices.contains(currentIndex) else { return nil }
        return resourceLeases[currentIndex]
    }

    var rank: Int {
        if isPause == true { return 3 }
        if isPromoted { return 2 }
        return priority == .high ? 1 : 0
    }

    /// The same total order for admission and display.
    public func precedes(_ other: Self) -> Bool {
        if rank != other.rank { return rank > other.rank }
        return (ticket ?? .max, id ?? "") < (other.ticket ?? .max, other.id ?? "")
    }

    /// Read and probe the same inode, even during a simultaneous progress update.
    public static func live(at path: String) -> Self? {
        WaitProbe(directory: AT_FDCWD, name: path)?.record
    }
}

/// Darwin reports BSD flocks through F_GETLK. This never acquires or converts a lock.
func hasExclusiveLock(_ descriptor: Int32) -> Bool {
    var query = Darwin.flock()
    query.l_type = Int16(F_WRLCK)
    query.l_whence = Int16(SEEK_SET)
    return fcntl(descriptor, F_GETLK, &query) == 0 && query.l_type == F_WRLCK
}

final class WaitProbe {
    let descriptor: Int32
    let record: WaitRecord

    /// Only the record lock proves liveness. A stopped coordinator keeps
    /// that lock but cannot take its turn until continued.
    var canAdvance: Bool {
        hasExclusiveLock(descriptor) && Self.isStopped(record.coordinatorPID) != true
    }

    static func isStopped(_ pid: pid_t) -> Bool? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let bytes = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard bytes == size else { return nil }
        return info.pbi_status == 4  // SSTOP
    }

    init?(directory: Int32, name: String) {
        let fd = openat(directory, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        var keep = false
        defer { if !keep { _ = close(fd) } }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o777 == 0o600,
              (1...off_t(WaitRecord.maximumBytes)).contains(info.st_size), hasExclusiveLock(fd) else { return nil }
        var data = Data(count: Int(info.st_size))
        guard data.withUnsafeMutableBytes({ read(fd, $0.baseAddress, $0.count) }) == info.st_size,
              let record = try? JSONDecoder().decode(WaitRecord.self, from: data),
              record.schemaVersion == WaitRecord.currentSchemaVersion,
              record.current != nil, record.priority != nil, record.ticket != nil,
              let id = record.id, UUID(uuidString: id) != nil,
              name == id + ".json" || name.hasSuffix("/" + id + ".json") else { return nil }
        self.record = record
        descriptor = fd
        keep = true
    }

    deinit { _ = close(descriptor) }
}

/// Each replacement is already locked when it becomes visible. Closing the old
/// description invalidates cached probes even if the directory timestamp did not change.
final class PublishedWait {
    private let name: String
    private let promotionName: String
    private let directory: Int32
    private var descriptor: Int32 = -1

    init?(_ record: WaitRecord, paths: AgentLeasePaths) {
        guard let id = record.id, let directory = try? paths.openWaitsDirectory() else { return nil }
        self.directory = directory
        name = id + ".json"
        promotionName = PromotionRequest.name(for: id)
        guard update(record) else { return nil }
    }

    @discardableResult
    func update(_ record: WaitRecord) -> Bool {
        guard let data = try? JSONEncoder().encode(record), data.count <= WaitRecord.maximumBytes else { return false }
        let temporary = ".\(name).tmp"
        let fd = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        guard fchmod(fd, 0o600) == 0, flock(fd, LOCK_EX | LOCK_NB) == 0,
              data.withUnsafeBytes({ Darwin.write(fd, $0.baseAddress, $0.count) }) == data.count,
              renameat(directory, temporary, directory, name) == 0 else {
            _ = unlinkat(directory, temporary, 0)
            _ = close(fd)
            return false
        }
        if descriptor >= 0 { _ = close(descriptor) }
        descriptor = fd
        return true
    }

    /// Only this waiter can publish a new rank. Do not change the local
    /// decision until other processes can observe the corresponding record.
    func promoteIfRequested(_ request: WaitRecord) -> WaitRecord? {
        guard !request.isPromoted,
              let signal = PromotionRequest.pending(directory: directory, name: promotionName) else { return nil }
        var promoted = request
        promoted.isPromoted = true
        guard update(promoted) else { return nil }
        signal.acknowledge()
        return promoted
    }

    func remove() {
        guard descriptor >= 0 else { return }
        _ = unlinkat(directory, name, 0)
        _ = close(descriptor)
        descriptor = -1
    }

    deinit {
        remove()
        _ = close(directory)
    }
}
