import ArgumentParser
import Darwin
import Foundation
import ThreeCore

struct PlanningRunCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "planning-run", abstract: "Supervise an already claimed local planning command.", shouldDisplay: false)
    @Argument var runID: String

    func run() async throws {
        guard UUID(uuidString: runID)?.uuidString == runID,
              let database = ProcessInfo.processInfo.environment["THREE_DB"], database.hasPrefix("/") else {
            throw ValidationError("Planning supervision needs a run UUID and absolute THREE_DB.")
        }
        // The real executable, not argv[0], which is cwd-relative when three runs by bare name.
        // Resolved before claiming supervision so a failure can't strand the run.
        guard let helper = Bundle.main.executableURL?.resolvingSymlinksInPath() else {
            throw ValidationError("Can't tell where this three lives.")
        }
        var input = stat()
        guard fstat(STDIN_FILENO, &input) == 0, input.st_mode & S_IFMT == S_IFIFO else {
            throw ValidationError("Planning supervision needs the app's control pipe.")
        }
        let store = try store()
        guard let run = try store.planningRun(runID), run.status == .running, run.processGroup == nil else {
            throw ValidationError("Planning claim is inactive or already supervised.")
        }
        try store.recordPlanningSupervisor(runID, pid: getpid())
        let now = Date()
        guard run.isWithinWindow(at: now) else {
            try store.finishPlanningRun(runID, result: .init(status: now.timeIntervalSince1970 >= run.deadline.timeIntervalSince1970 ? .timedOut : .cancelled,
                                                            error: "Planning expired or its local date changed before launch. No command was started."))
            return
        }
        let command = PlanningCommand()
        let channel = FileHandle.standardInput
        channel.readabilityHandler = { handle in
            if handle.availableData.isEmpty {
                command.cancel()
                handle.readabilityHandler = nil
            }
        }
        defer { channel.readabilityHandler = nil }
        let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let environment = PlanningCommand.environment(run: run, helper: helper,
                                                      database: URL(fileURLWithPath: database), directory: directory)
        let result = await Task.detached {
            command.execute(run: run, directory: directory, environment: environment) {
                try store.recordPlanningProcess(run.id, group: $0)
            }
        }.value
        try store.finishPlanningRun(run.id, result: result)
    }
}
