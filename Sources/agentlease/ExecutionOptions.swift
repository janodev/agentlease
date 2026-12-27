import AgentLeaseCore
import ArgumentParser

struct ExecutionOptions: ParsableArguments, Sendable {
    @Option(name: .long, help: "Queue priority (normal or high). Overrides AGENTLEASE_PRIORITY and kind defaults.")
    var priority: String?

    @Option(
        name: .long,
        help: "Kind of work, such as compile, test, parallel-test, or performance-test. The state root's policy.json says which resources it takes."
    )
    var kind: String?

    @Option(
        name: .long,
        help: "Named resource to own exclusively; repeat for multiple resources."
    )
    var resource: [String] = []

    @Option(
        name: .long,
        help: "Named resource to own concurrently with other shared holders; repeatable."
    )
    var sharedResource: [String] = []

    @Option(name: .long, help: "Human-readable description stored in diagnostics.")
    var label: String?

    @Option(name: .long, help: "Opaque Bead correlation identifier.")
    var bead: String?

    @Option(name: .long, help: "Maximum acquisition time in seconds; waits forever by default.")
    var waitSeconds: Double?

    @Flag(name: .long, help: "Persist the full command argument array in the run record.")
    var recordArguments = false

    @Argument(
        parsing: .captureForPassthrough,
        help: "Executable and arguments following '--'."
    )
    var command: [String] = []

    mutating func validate() throws {
        guard command.first == "--" else {
            throw ValidationError("provide a command after '--'")
        }
        command.removeFirst()
        do {
            _ = try LeasePriority.resolve(option: priority)
            if kind == nil || !(resource + sharedResource).isEmpty {
                _ = try ResourceSet(exclusive: resource, shared: sharedResource)
            }
            try TextFieldValidator.validate(label, field: "label")
            try TextFieldValidator.validate(bead, field: "bead")
        } catch {
            throw ValidationError(String(describing: error))
        }
        if let waitSeconds,
           !waitSeconds.isFinite || waitSeconds < 0 {
            throw ValidationError("--wait-seconds must be finite and nonnegative")
        }
        guard !command.isEmpty else {
            throw ValidationError("provide a command after '--'")
        }
    }

    func resources(stateRoot: String) throws -> ResourceSet {
        guard let kind else { return try ResourceSet(exclusive: resource, shared: sharedResource) }
        return try LeasePolicy(stateRoot: stateRoot)
            .resources(for: kind, exclusive: resource, shared: sharedResource)
    }
}
