import Foundation

/// A report read off the main thread for a `.task(id:)`: the spinner on a first read, then the report or why it
/// couldn't be read.
enum ReportLoad<Report> {
    case loading
    case loaded(Report)
    case failed(String)

    var report: Report? {
        if case .loaded(let report) = self { return report }
        return nil
    }

    /// Runs `read` and returns what to show, or nil when the task was cancelled because its key changed: the
    /// cancellation also interrupts the read, and a cancelled read must not replace what a newer one shows.
    @MainActor
    static func read(_ read: () async throws -> Report) async -> ReportLoad? {
        do {
            let report = try await read()
            return Task.isCancelled ? nil : .loaded(report)
        } catch {
            return Task.isCancelled ? nil : .failed(error.localizedDescription)
        }
    }
}
