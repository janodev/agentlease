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

    private var key: String { "\(device):\(inode)" }

    private static func key(for root: String) -> String? {
        var info = stat()
        guard root.hasPrefix("/"), stat(root, &info) == 0 else { return nil }
        return "\(info.st_dev):\(info.st_ino)"
    }

    private static let environmentKey = "AGENTLEASE_OUTER_RESOURCES"
    private static let maximumBytes = 65_536

    /// Older tools carry unknown variables through but replace the run ID
    /// and marker. Recognize such a handoff without moving a known set to
    /// another registry just because AGENTLEASE_HOME changed.
    private struct Handoff: Codable {
        var scopes: [String: [String]] = [:]
        var runID: String?
        var marker: String?

        static func read(_ environment: [String: String]) -> Self {
            guard let value = environment[environmentKey], value.utf8.count <= maximumBytes else { return Self() }
            return (try? JSONDecoder().decode(Self.self, from: Data(value.utf8))) ?? Self()
        }

        func additionalNames(in environment: [String: String]) -> [String] {
            guard let names = environment[ChildEnvironment.heldResourcesKey], !names.isEmpty,
                  marker != names || runID != environment[ChildEnvironment.runIDKey] else { return [] }
            return names.split(separator: ",").map(String.init)
        }
    }

    func inherited(in environment: [String: String]) -> Set<String> {
        let handoff = Handoff.read(environment)
        var held = Set(handoff.scopes[key] ?? [])
        if let root = environment[AgentLeasePaths.homeEnvironmentKey],
           let inheritedKey = Self.key(for: root), inheritedKey != key { return held }
        // Older callers may provide the names alone. Err on the side of progress.
        held.formUnion(handoff.additionalNames(in: environment))
        return held
    }

    /// Keep a registry identity with each set. These are dependency hints only.
    static func addOuterLeases(
        from source: [String: String], to child: inout [String: String], adding: (String, ResourceSet)? = nil
    ) {
        var handoff = Handoff.read(source)
        let additional = handoff.additionalNames(in: source)
        if !additional.isEmpty, let root = source[AgentLeasePaths.homeEnvironmentKey], let key = key(for: root) {
            handoff.scopes[key, default: []].append(contentsOf: additional)
        }
        counts.withLock { counts in
            for (registry, held) in counts {
                handoff.scopes[registry.key, default: []].append(contentsOf: held.keys)
            }
        }
        if let (root, resources) = adding, let key = key(for: root) {
            handoff.scopes[key, default: []].append(contentsOf: resources.resources.map(\.value))
        }
        child[environmentKey] = nil
        guard !handoff.scopes.isEmpty else { return }
        handoff.scopes = handoff.scopes.mapValues { Set($0).sorted() }
        handoff.runID = child[ChildEnvironment.runIDKey]
        handoff.marker = child[ChildEnvironment.heldResourcesKey]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(handoff), data.count <= maximumBytes else { return }
        child[environmentKey] = String(decoding: data, as: UTF8.self)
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

/// Look up files in this registry only. No descriptor is duplicated, locked
/// or unlocked. FWASLOCKED is a conservative hint for cycle detection.
struct OpenLeaseFiles {
    private var held: [Int32: String] = [:]
    private(set) var pending = Set<String>()

    init(pid: pid_t, paths: AgentLeasePaths) {
        let stride = MemoryLayout<proc_fdinfo>.stride
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return }
        var files = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride + 32)
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &files, Int32(files.count * stride))
        guard bytes > 0 else { return }
        for file in files.prefix(Int(bytes) / stride) where file.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            guard let (name, locked) = Self.inspect(pid: pid, fd: file.proc_fd, paths: paths) else { continue }
            if locked { held[file.proc_fd] = name }
            else { pending.insert(name) }
        }
    }

    var heldNames: [String]? { held.isEmpty ? nil : Set(held.values).sorted() }

    /// A descriptor may close or be reused while a request waits.
    func stillHeld(in paths: AgentLeasePaths) -> [String]? {
        guard !held.isEmpty else { return nil }
        let names = held.compactMap { fd, name -> String? in
            guard let (current, locked) = Self.inspect(pid: getpid(), fd: fd, paths: paths),
                  locked, current == name else { return nil }
            return name
        }
        return names.isEmpty ? nil : Set(names).sorted()
    }

    private static func inspect(pid: pid_t, fd: Int32, paths: AgentLeasePaths) -> (String, Bool)? {
        var info = vnode_fdinfowithpath()
        let count = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
        guard proc_pidfdinfo(pid, fd, PROC_PIDFDVNODEPATHINFO, &info, count) == count else { return nil }
        let path = withUnsafeBytes(of: &info.pvip.vip_path) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
        guard path.hasSuffix(".lock"), let component = path.split(separator: "/").last,
              component.utf8.count == 64 + ".lock".utf8.count else { return nil }
        let name = String(component)
        var named = stat()
        let opened = info.pvip.vip_vi.vi_stat
        guard fstatat(paths.locksDirectoryDescriptor, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
              named.st_dev == opened.vst_dev, named.st_ino == opened.vst_ino else { return nil }
        return (name, info.pfi.fi_openflags & 0x4000 != 0)
    }
}
