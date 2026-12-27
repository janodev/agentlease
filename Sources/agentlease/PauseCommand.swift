import AgentLeaseCore
import ArgumentParser
import Foundation

struct PauseCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "pause", abstract: "Drain and hold every policy resource until resume or Ctrl-C."
    )

    mutating func run() async throws {
        guard !ChildEnvironment.isNested() else { throw ValidationError("cannot pause inside a lease") }
        let paths = try AgentLeasePaths.open()
        let policy: LeasePolicy
        do { policy = try LeasePolicy(stateRoot: paths.rootPath) }
        catch { throw ValidationError(String(describing: error)) }
        let relay = try SignalRelay()
        defer { relay.restore() }
        guard let session = try PauseSession(paths: paths) else {
            stderr("a pause is already in progress")
            throw ExitCode.failure
        }
        stderr("pausing — waiting for all policy resources")
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await session.hold(paths: paths, policy: policy, report: stderr) }
            group.addTask { try await session.awaitResume() }
            group.addTask { _ = await relay.nextSignal() }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
        stderr("pause ended")
    }
}

struct ResumeCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "resume", abstract: "End an active or pending pause."
    )

    mutating func run() async throws {
        let resumed = try await PauseSession.resume(
            paths: AgentLeasePaths.open(),
            expected: ProcessInfo.processInfo.environment[PauseSession.resumeSessionKey]
        )
        stderr(resumed ? "resumed" : "no pause in progress")
    }
}
