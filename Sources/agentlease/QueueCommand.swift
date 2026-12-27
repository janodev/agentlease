import AgentLeaseCore
import ArgumentParser
import Foundation

struct QueueCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "queue", abstract: "List live waits in admission order with their promotion IDs."
    )

    @Flag(name: .long, help: "Emit versioned JSON.")
    var json = false

    mutating func run() throws {
        do {
            let entries = try QueueControl.entries(paths: AgentLeasePaths.open()).compactMap {
                Entry(record: $0.record, stopped: $0.stopped)
            }
            if json {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                var data = try encoder.encode(Report(entries: entries))
                data.append(0x0a)
                FileHandle.standardOutput.write(data)
            } else if entries.isEmpty {
                print("no tasks waiting")
            } else {
                for entry in entries { print(entry.line) }
            }
        } catch {
            throw queueError(error)
        }
    }

    private struct Report: Encodable {
        let schemaVersion = 1
        let entries: [Entry]
    }

    private struct Entry: Encodable {
        let id: String
        let coordinatorPID: Int32
        let priority: LeasePriority
        let label: String?
        let current: ResourceLease
        let startedAt: String
        let isPromoted: Bool
        let isStopped: Bool
        let isPause: Bool

        init?(record: WaitRecord, stopped: Bool) {
            guard let id = record.id, let priority = record.priority, let current = record.current else { return nil }
            self.id = id
            coordinatorPID = record.coordinatorPID
            self.priority = priority
            label = record.label
            self.current = current
            startedAt = record.startedAt
            isPromoted = record.isPromoted
            isStopped = stopped
            isPause = record.isPause == true
        }

        var line: String {
            let rank = isPause ? "Pause" : isPromoted ? "Run Next" : priority.rawValue
            let status = isStopped ? "stopped \(rank)" : rank
            let title = label.map { "  " + AgentLeaseFailure.sanitized($0) } ?? ""
            return "\(id)  \(status)  pid=\(coordinatorPID)  \(current.mode.rawValue) \(current.resource.value)\(title)"
        }
    }
}

struct PromoteCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "promote", abstract: "Run one waiting request ahead of high priority, after any pause."
    )

    @Argument(help: "The complete wait UUID shown by agentlease queue.")
    var waitID: String

    mutating func run() async throws {
        guard let id = UUID(uuidString: waitID) else {
            throw ValidationError("expected a wait UUID from agentlease queue")
        }
        let result: QueueControl.Promotion
        do {
            result = try await QueueControl.promote(id, paths: AgentLeasePaths.open())
        } catch {
            throw queueError(error)
        }
        switch result {
        case .promoted:
            stderr("Run Next accepted for \(id.uuidString)")
            return
        case .notWaiting:
            stderr("no live wait with ID \(id.uuidString) in this registry")
        case .stopped:
            stderr("continue the stopped task before promoting it")
        case .pause:
            stderr("a pause already has the highest priority")
        }
        throw ExitCode.failure
    }
}

private func queueError(_ error: Error) -> ExitCode {
    if let path = error as? AgentLeasePathError { stderr(path.failure.description) }
    else { stderr(String(describing: error)) }
    return ExitCode(70)
}
