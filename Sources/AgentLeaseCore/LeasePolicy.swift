import Darwin
import Foundation

/// Which leases each kind of work takes, such as compiling or testing.
///
/// Commands and tools name the kind, so that a rule changes in one place for all of them. The
/// state root can hold a `policy.json` that replaces the leases of the standard kinds or adds more:
///
///     { "parallel-test": { "exclusive": ["host:parallel-test"], "shared": ["host:test"] } }
public struct LeasePolicy: Equatable, Sendable {
    public static let fileName = "policy.json"
    private static let maximumBytes = 65_536

    /// The policy where no file says otherwise.
    public static let standard = LeasePolicy(kinds: standardKinds)

    private static let standardKinds: [String: Leases] = [
        "compile": Leases(exclusive: ["host:compile"]),
        "test": Leases(shared: ["host:test"]),
        // For suites that use every core on their own. Sorted before `host:test`, so that one
        // waiting for its turn does not hold up a performance test.
        "parallel-test": Leases(exclusive: ["host:parallel-test"], shared: ["host:test"]),
        "performance-test": Leases(exclusive: ["host:compile", "host:test"]),
    ]

    private struct Leases: Decodable, Equatable, Sendable {
        var exclusive: [String] = []
        var shared: [String] = []
        var priority: LeasePriority?

        init(exclusive: [String] = [], shared: [String] = []) {
            self.exclusive = exclusive
            self.shared = shared
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: Key.self)
            // Ignoring a misspelled key would run the work without that lease.
            for key in container.allKeys where !["exclusive", "shared", "priority"].contains(key.stringValue) {
                throw LeasePolicy.failure("unknown key \"\(key.stringValue)\"")
            }
            let priorityKey = Key(stringValue: "priority")
            if container.contains(priorityKey) {
                guard let value = try? container.decode(LeasePriority.self, forKey: priorityKey) else {
                    throw LeasePolicy.failure("priority must be normal or high")
                }
                priority = value
                if container.allKeys.count == 1, let kind = decoder.codingPath.last?.stringValue,
                   let standard = LeasePolicy.standardKinds[kind] {
                    exclusive = standard.exclusive
                    shared = standard.shared
                    return
                }
            }
            exclusive = try container.decodeIfPresent([String].self, forKey: Key(stringValue: "exclusive")) ?? []
            shared = try container.decodeIfPresent([String].self, forKey: Key(stringValue: "shared")) ?? []
        }
    }

    private struct Key: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    private let leases: [String: Leases]

    private init(kinds: [String: Leases]) {
        leases = kinds
    }

    /// Reads the policy of a state root. A file that cannot be used is an error, because going on
    /// without it could run work without its leases.
    public init(stateRoot: String) throws {
        guard let data = try Self.contents(of: stateRoot + "/" + Self.fileName) else {
            self = .standard
            return
        }
        let changes: [String: Leases]
        do {
            changes = try JSONDecoder().decode([String: Leases].self, from: data)
        } catch let error as AgentLeaseFailure {
            throw error
        } catch {
            throw Self.failure("not a JSON object of kinds with \"exclusive\" and \"shared\" lists")
        }
        for (kind, leases) in changes {
            do {
                _ = try ResourceSet(exclusive: leases.exclusive, shared: leases.shared)
            } catch {
                throw Self.failure("kind \"\(kind)\": \(error)")
            }
        }
        self.init(kinds: Self.standardKinds.merging(changes) { $1 })
    }

    public var kinds: [String] { leases.keys.sorted() }

    /// Every resource that some kind takes.
    public var resources: Set<String> { Set(leases.values.flatMap { $0.exclusive + $0.shared }) }

    /// The leases of a kind, together with any others that the work needs.
    public func resources(
        for kind: String, exclusive: [String] = [], shared: [String] = []
    ) throws -> ResourceSet {
        guard let leases = leases[kind] else {
            throw Self.failure("unknown kind \"\(kind)\"; known kinds are \(kinds.joined(separator: ", "))")
        }
        return try ResourceSet(
            exclusive: leases.exclusive + exclusive, shared: leases.shared + shared,
            priority: leases.priority ?? (kind == "performance-test" ? .high : .normal)
        )
    }

    private static func contents(of path: String) throws -> Data? {
        let descriptor = Darwin.open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            let code = errno
            var status = stat()
            // A link to nowhere is not the same as no file.
            if code == ENOENT, lstat(path, &status) != 0 { return nil }
            throw failure(AgentLeaseFailure.systemMessage(for: code), errorNumber: code)
        }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG,
              status.st_uid == geteuid(), status.st_mode & 0o022 == 0 else {
            throw failure("not a regular file that only its owner can write")
        }
        guard status.st_size <= maximumBytes else { throw failure("larger than \(maximumBytes) bytes") }
        do {
            return try file.readToEnd() ?? Data()
        } catch {
            throw failure(String(describing: error))
        }
    }

    private static func failure(_ message: String, errorNumber: Int32? = nil) -> AgentLeaseFailure {
        AgentLeaseFailure(kind: .environment, operation: "leasePolicy", errorNumber: errorNumber,
                          message: "\(fileName): \(message)")
    }
}
