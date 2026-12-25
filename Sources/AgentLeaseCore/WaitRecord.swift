import Darwin
import Foundation

/// Since when a process has been waiting for its leases.
///
/// The record exists while the process waits. A killed process leaves it behind, so it is no
/// evidence that anything still waits.
public struct WaitRecord: Codable, Equatable, Sendable {
    /// The folder of the state root that holds one JSON file for each wait.
    public static let directoryName = "waits"

    public let schemaVersion: Int
    public let coordinatorPID: Int32
    /// Everything the process asked for, including what it already got.
    public let resourceLeases: [ResourceLease]
    public let startedAt: String

    public init(
        schemaVersion: Int = 1,
        coordinatorPID: Int32,
        resourceLeases: [ResourceLease],
        startedAt: String
    ) {
        self.schemaVersion = schemaVersion
        self.coordinatorPID = coordinatorPID
        self.resourceLeases = resourceLeases
        self.startedAt = startedAt
    }
}

/// A wait record on disk. The caller holds a registry claim until it has removed the record.
struct PublishedWait {
    private let name: String
    private let paths: AgentLeasePaths

    /// Nil if the record cannot be written. That must not keep anyone from getting a lease.
    init?(_ record: WaitRecord, paths: AgentLeasePaths) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(record),
              let directory = try? paths.openWaitsDirectory() else { return nil }
        defer { _ = Darwin.close(directory) }

        // Renaming keeps readers from seeing half a record. Nobody needs it after a crash of the
        // system, so unlike a run record it is not synced.
        let name = UUID().uuidString + ".json"
        let temporaryName = ".\(name).tmp"
        let descriptor = openat(
            directory, temporaryName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600
        )
        guard descriptor >= 0 else { return nil }
        let isWritten = fchmod(descriptor, 0o600) == 0
            && data.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) } == data.count
        _ = Darwin.close(descriptor)
        guard isWritten, renameat(directory, temporaryName, directory, name) == 0 else {
            _ = unlinkat(directory, temporaryName, 0)
            return nil
        }
        self.name = name
        self.paths = paths
    }

    func remove() {
        _ = unlinkat(paths.rootDirectoryDescriptor, "\(WaitRecord.directoryName)/\(name)", 0)
    }
}
