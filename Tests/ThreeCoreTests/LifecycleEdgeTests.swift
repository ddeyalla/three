import Foundation
import GRDB
import Testing
@testable import ThreeCore

private func edgeStore() throws -> Store {
    try Store(url: FileManager.default.temporaryDirectory.appendingPathComponent("three-edge-\(UUID().uuidString)/db.sqlite"))
}

private func work(_ title: String) -> NewTask {
    NewTask(title: title, category: "Coding", blockMinutes: 30)
}

// MARK: A soft-deleted plan

@Test func softDeletedPlanLeavesItsDayPlannable() throws {
    let store = try edgeStore()
    let day = DayKey.today.adding(days: 1)
    let old = try store.addTask(work("Old plan's task"), day: day, source: .app)
    try store.commit(day: day)
    try store.db.write { try $0.execute(sql: "UPDATE dayPlan SET deletedAt = ? WHERE day = ?", arguments: [Date(), day]) }

    let fresh = try store.addTask(work("Fresh"), day: day, source: .cli)
    let snapshot = try store.snapshot(for: day)
    #expect(snapshot.plan?.status == .draft)
    #expect(snapshot.plan?.committedAt == nil)
    #expect(snapshot.plan?.source == .cli)
    // The old plan's tasks went with it and stay gone.
    #expect(snapshot.tasks.map(\.id) == [fresh.id])
    #expect(throws: ThreeError.noSuchTask(old.id)) { try store.updateTask(old.id, title: "Back?") }
    // Committing again records this plan's commitment, not the deleted one's.
    try store.commit(day: day)
    #expect(try store.planCommitment(for: day)?.tasks.map(\.taskId) == [fresh.id])
}

@Test func softDeletedPlanAcceptsReplanningAndCarry() throws {
    let store = try edgeStore()
    let day = DayKey.today.adding(days: 2)
    try store.setPlan([work("Gone")], day: day, source: .mcp, commit: false)
    try store.db.write { try $0.execute(sql: "UPDATE dayPlan SET deletedAt = ? WHERE day = ?", arguments: [Date(), day]) }
    try store.setPlan([work("Replanned")], day: day, source: .mcp, commit: false)
    #expect(try store.snapshot(for: day).tasks.map(\.task.title) == ["Replanned"])

    let later = day.adding(days: 1)
    try store.setPlan([work("Gone too")], day: later, source: .mcp, commit: false)
    try store.db.write { try $0.execute(sql: "UPDATE dayPlan SET deletedAt = ? WHERE day = ?", arguments: [Date(), later]) }
    let source = try #require(try store.snapshot(for: day).tasks.first)
    let copy = try store.carry(source.id, to: .day(later))
    #expect(try store.snapshot(for: later).tasks.map(\.id) == [copy.id])
}

@Test func softDeletedClosedDayStaysClosed() throws {
    let store = try edgeStore()
    let day = DayKey.today.adding(days: -1)
    let task = try store.addTask(work("Finished"), day: day, source: .app)
    try store.commit(day: day)
    try store.setTaskStatus(task.id, .done)
    guard case .closed = try store.closeDay(day) else { Issue.record("The day should close."); return }
    try store.db.write { try $0.execute(sql: "UPDATE dayPlan SET deletedAt = ? WHERE day = ?", arguments: [Date(), day]) }
    #expect(throws: ThreeError.invalid("A closed day cannot be changed.")) { try store.addTask(work("Late"), day: day, source: .app) }
}

// MARK: Reopening dismissed work

@Test func reopeningDismissedWorkByScheduleClearsTheDismissal() throws {
    let store = try edgeStore()
    let oldDay = DayKey.today.adding(days: -2)
    let sameDay = try store.addTask(work("Reopen in place"), day: oldDay, source: .app)
    let toInbox = try store.addTask(work("Reopen to inbox"), day: oldDay, source: .app)
    for id in [sameDay.id, toInbox.id] { try store.dismissCarry(id) }

    try store.schedule(sameDay.id, on: oldDay)
    try store.schedule(toInbox.id, on: nil)
    #expect(try store.carryDecision(for: sameDay.id) == nil)
    #expect(try store.carryDecision(for: toInbox.id) == nil)
    // Back in Carry-over, it can be accepted again.
    #expect(try store.carryover(before: .today).map(\.id) == [sameDay.id])
    let copy = try store.carry(sameDay.id, to: .day(.today))
    #expect(try store.carryDecision(for: sameDay.id)?.copyTaskId == copy.id)
}

@Test func reopeningDismissedWorkByStatusClearsTheDismissal() throws {
    let store = try edgeStore()
    let oldDay = DayKey.today.adding(days: -2)
    let task = try store.addTask(work("Changed my mind"), day: oldDay, source: .app)
    try store.dismissCarry(task.id)
    try store.setTaskStatus(task.id, .todo)
    #expect(try store.carryDecision(for: task.id) == nil)
    #expect(try store.carry(task.id, to: .day(.today)).carriedFromTaskId == task.id)
}

@Test func droppingDismissedWorkAgainKeepsTheDismissal() throws {
    let store = try edgeStore()
    let oldDay = DayKey.today.adding(days: -2)
    let task = try store.addTask(work("Still dismissed"), day: oldDay, source: .app)
    try store.dismissCarry(task.id)
    try store.updateTask(task.id, notes: "A note")
    try store.setTaskStatus(task.id, .dropped)
    #expect(try store.carryDecision(for: task.id)?.decision == .dismissed)
}

// MARK: Replanning a full day

@Test func replanThatKeepsWorkSaysTheKeptTasksUseTheSlots() throws {
    let store = try edgeStore()
    let day = DayKey.today
    let planned = try (1...3).map { try store.addTask(work("Kept \($0)"), day: day, source: .app) }
    for task in planned { try store.setTaskStatus(task.id, .done) }
    let before = try store.snapshot(for: day).tasks

    #expect(throws: ThreeError.replanFull(kept: 3)) {
        try store.setPlan((1...3).map { work("New \($0)") }, day: day, source: .mcp, commit: true)
    }
    let message = ThreeError.replanFull(kept: 3).localizedDescription
    #expect(message.contains("keeps 3 tasks"))
    #expect(message.contains("at most 2"))
    #expect(try store.snapshot(for: day).tasks == before)
    #expect(try store.snapshot(for: day).plan?.status == .draft)

    try store.setPlan((1...2).map { work("New \($0)") }, day: day, source: .mcp, commit: true)
    #expect(try store.snapshot(for: day).activeTaskCount == 5)
}

@Test func replanWithNothingKeptKeepsTheUsualCapError() throws {
    let store = try edgeStore()
    #expect(throws: ThreeError.tooManyTasks) {
        try store.setPlan((1...6).map { work("New \($0)") }, day: .today, source: .mcp, commit: false)
    }
}

@Test func replanErrorKeepsEarlierValidationFirst() throws {
    let store = try edgeStore()
    let planned = try (1...4).map { try store.addTask(work("Kept \($0)"), source: .app) }
    for task in planned { try store.setTaskStatus(task.id, .done) }
    // The first new task is invalid, so its error wins over the full day, as before.
    #expect(throws: ThreeError.invalid("A task needs a title.")) {
        try store.setPlan([work(" "), work("Second"), work("Third")], day: .today, source: .mcp, commit: false)
    }
}
