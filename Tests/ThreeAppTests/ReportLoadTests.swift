import Foundation
import Testing
@testable import ThreeApp

/// A report screen's `.task(id:)` is cancelled when its key changes. The superseded read must show nothing, so it
/// can't replace what the newer read shows; a read that finishes shows its report or why it failed.
@MainActor
@Suite struct ReportLoadTests {
    private struct Unreadable: LocalizedError {
        var errorDescription: String? { "The report couldn't be read." }
    }

    /// Whether `read`, run in a task cancelled before it starts as a key change does, shows nothing.
    private func showsNothingWhenSuperseded(_ read: @escaping @Sendable () async throws -> Int) async -> Bool {
        await Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await ReportLoad.read(read) == nil
        }.value
    }

    @Test func aCancelledReadShowsNothingWhetherItSucceedsOrFails() async {
        #expect(await showsNothingWhenSuperseded { 42 })
        #expect(await showsNothingWhenSuperseded { throw Unreadable() })
    }

    @Test func aFinishedReadShowsItsReportOrWhyItFailed() async {
        #expect(await ReportLoad.read { 42 }?.report == 42)
        guard case .failed(let message)? = await ReportLoad<Int>.read({ throw Unreadable() }) else {
            Issue.record("A failed read should say why")
            return
        }
        #expect(message == "The report couldn't be read.")
    }
}
