@testable import AgentLeaseCore
import Darwin
import Foundation
import Testing

@Suite("Lease policy")
struct LeasePolicyTests {
    @Test("Without a file, the standard kinds apply")
    func standardKinds() throws {
        let policy = try withPolicy(nil) { try LeasePolicy(stateRoot: $0.path) }
        #expect(policy == .standard)
        #expect(policy.kinds == ["compile", "parallel-test", "performance-test", "test"])
        #expect(policy.resources == ["host:compile", "host:parallel-test", "host:test"])
        #expect(try policy.resources(for: "compile") == ResourceSet(["host:compile"]))
        #expect(try policy.resources(for: "test") == ResourceSet(exclusive: [], shared: ["host:test"]))
        #expect(try policy.resources(for: "performance-test") == ResourceSet(["host:compile", "host:test"]))
        #expect(throws: AgentLeaseFailure.self) { try policy.resources(for: "typo") }
    }

    @Test("Waiting for the turn of a parallel suite does not hold host:test")
    func parallelTestOrder() throws {
        let leases = try LeasePolicy.standard.resources(for: "parallel-test").leases
        #expect(leases.map(\.resource.value) == ["host:parallel-test", "host:test"])
        #expect(leases.map(\.mode) == [.exclusive, .shared])
    }

    @Test("A file replaces and adds kinds, and keeps the others")
    func fileChangesKinds() throws {
        let json = #"{"test": {"exclusive": ["host:test"]}, "render": {"exclusive": ["gpu"], "shared": ["host:test"]}}"#
        let policy = try withPolicy(json) { try LeasePolicy(stateRoot: $0.path) }
        #expect(try policy.resources(for: "test") == ResourceSet(["host:test"]))
        #expect(try policy.resources(for: "render", shared: ["cache"])
            == ResourceSet(exclusive: ["gpu"], shared: ["host:test", "cache"]))
        #expect(try policy.resources(for: "compile") == ResourceSet(["host:compile"]))
        #expect(throws: ResourceValidationError.duplicate("gpu")) {
            try policy.resources(for: "render", exclusive: ["gpu"])
        }
    }

    @Test("A file that cannot be used is an error", arguments: [
        "", "{", "[]", #"{"test": {"exclusve": ["host:test"]}}"#, #"{"test": {}}"#,
        #"{"test": {"shared": ["not valid"]}}"#, #"{"test": {"shared": ["a"], "exclusive": ["a"]}}"#,
        #"{"test": "host:test"}"#,
    ])
    func unusableFiles(json: String) throws {
        try withPolicy(json) { root -> Void in
            #expect(throws: AgentLeaseFailure.self) { try LeasePolicy(stateRoot: root.path) }
        }
    }

    @Test("Others must not be able to change the policy, and a broken link is not a missing file")
    func unsafeFiles() throws {
        try withPolicy("{}") { root -> Void in
            let file = root.appendingPathComponent(LeasePolicy.fileName).path
            try #require(chmod(file, 0o666) == 0)
            #expect(throws: AgentLeaseFailure.self) { try LeasePolicy(stateRoot: root.path) }
            try #require(unlink(file) == 0 && symlink("/nonexistent/policy.json", file) == 0)
            #expect(throws: AgentLeaseFailure.self) { try LeasePolicy(stateRoot: root.path) }
        }
    }

    private func withPolicy<Result>(_ json: String?, _ body: (URL) throws -> Result) throws -> Result {
        let root = try makeAgentLeaseTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try json.map { try Data($0.utf8).write(to: root.appendingPathComponent(LeasePolicy.fileName)) }
        return try body(root)
    }
}
