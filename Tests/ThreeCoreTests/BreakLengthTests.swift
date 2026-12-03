import Foundation
import Testing
@testable import ThreeCore

/// The reflection's Start break button names a length; that length is the break that starts.
@Suite struct BreakLengthTests {
    @Test func theBreakShownIsTheBreakThatStarts() throws {
        let store = try Store(url: FileManager.default.temporaryDirectory.appendingPathComponent("three-break-\(UUID().uuidString)/db.sqlite"))
        let day = DayKey("2026-11-11")!
        let start = day.startDate.addingTimeInterval(9 * 3600)
        let task = try store.addTask(NewTask(title: "Long run", category: "Coding", blockMinutes: 120), day: day, source: .app)
        try store.startFocus(taskId: task.id, minutes: 120, now: start)
        // 99 minutes in, the button said 5 minutes; by the click, 101 minutes have passed and the suggestion is 15.
        #expect(try store.suggestedBreakMinutes(now: start.addingTimeInterval(99 * 60)) == 5)
        let click = start.addingTimeInterval(101 * 60)
        #expect(try store.suggestedBreakMinutes(now: click) == 15)
        try store.finishFocus(outcome: .progress, rating: .okay, note: nil, markTaskDone: false,
                              continuation: .break, breakMinutes: 5, now: click)
        let rest = try #require(try store.snapshot(for: day, now: click).running)
        #expect(rest.kind == .break && rest.plannedSeconds == 5 * 60)
    }

    @Test func withoutALengthTheSuggestionStillApplies() throws {
        let store = try Store(url: FileManager.default.temporaryDirectory.appendingPathComponent("three-break-\(UUID().uuidString)/db.sqlite"))
        let day = DayKey("2026-11-11")!
        let start = day.startDate.addingTimeInterval(9 * 3600)
        let task = try store.addTask(NewTask(title: "Long run", category: "Coding", blockMinutes: 120), day: day, source: .app)
        try store.startFocus(taskId: task.id, minutes: 120, now: start)
        let click = start.addingTimeInterval(101 * 60)
        try store.finishFocus(outcome: .progress, rating: .okay, note: nil, markTaskDone: false, then: .takeBreak, now: click)
        #expect(try store.snapshot(for: day, now: click).running?.plannedSeconds == 15 * 60)
    }
}
