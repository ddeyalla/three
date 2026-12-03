import Foundation
import GRDB
import Testing
@testable import ThreeCore

private func statusStore() throws -> Store {
    try Store(url: FileManager.default.temporaryDirectory.appendingPathComponent("three-status-\(UUID().uuidString)/db.sqlite"))
}

private func work(_ title: String) -> NewTask {
    NewTask(title: title, category: "Coding", blockMinutes: 30)
}

// MARK: Replanning keeps touched work

@Test func replanningKeepsAcceptedCarryCopies() throws {
    let store = try statusStore()
    let tomorrow = DayKey.today.adding(days: 1)
    let task = try store.addTask(work("Carry me"), source: .app)
    try store.commit()
    let copy = try store.carry(task.id, to: .day(tomorrow))
    try store.setPlan([work("Agent's pick")], day: tomorrow, source: .mcp, commit: false)
    let day = try store.snapshot(for: tomorrow)
    #expect(day.tasks.map(\.id).contains(copy.id))
    #expect(day.tasks.map(\.task.title) == ["Carry me", "Agent's pick"])
    #expect(try store.carry(task.id, to: .day(tomorrow)).id == copy.id)
}

@Test func replanningKeepsTasksMarkedDoneWithoutATimer() throws {
    let store = try statusStore()
    let task = try store.addTask(work("Done by hand"), source: .app)
    try store.addTask(work("Untouched"), source: .app)
    try store.setTaskStatus(task.id, .done)
    try store.setPlan([work("Replacement")], day: .today, source: .mcp, commit: true)
    #expect(try store.snapshot().tasks.map(\.task.title) == ["Done by hand", "Replacement"])
    #expect(try store.logbook().flatMap(\.tasks).map(\.id) == [task.id])
}

@Test func carryingAgainAfterTheCopyWasRemovedIsRefused() throws {
    let store = try statusStore()
    let tomorrow = DayKey.today.adding(days: 1)
    let task = try store.addTask(work("Carry me"), source: .app)
    let copy = try store.carry(task.id, to: .day(tomorrow))
    try store.removeTask(copy.id)
    #expect(throws: ThreeError.self) { try store.carry(task.id, to: .day(tomorrow)) }
    #expect(throws: ThreeError.self) { try store.carry(task.id, to: .dayAfterPlan) }
}

// MARK: Status changes

@Test func countsTowardPlanLeavesOutDroppedAndCarried() {
    #expect(TaskStatus.allCases.filter(\.countsTowardPlan) == [.todo, .active, .done, .partial])
}

@Test func carriedCannotBeSetDirectly() throws {
    let store = try statusStore()
    let task = try store.addTask(work("Stay put"), source: .app)
    #expect(throws: ThreeError.self) { try store.setTaskStatus(task.id, .carried) }
    #expect(throws: ThreeError.self) { try store.updateTask(task.id, status: .carried, notes: "Moved") }
    let row = try #require(try store.snapshot().tasks.first)
    #expect(row.task.status == .todo)
    #expect(row.task.notes == "")
    #expect(try store.carryDecision(for: task.id) == nil)
}

@Test func completingARunningTaskEndsItsBlockUnratedWithTheNote() throws {
    let store = try statusStore()
    let task = try store.addTask(work("Ship it"), source: .cli)
    try store.startFocus(taskId: task.id)
    try store.setTaskStatus(task.id, .done, sessionNote: "Shipped the fix")
    let snap = try store.snapshot()
    let session = try #require(snap.sessions.last)
    #expect(snap.running == nil)
    #expect(session.outcome == .done)
    #expect(session.focusRating == nil)
    #expect(session.note == "Shipped the fix")
    #expect(snap.tasks[0].task.status == .done)
}

@Test func completingAnotherTaskLeavesTheRunningBlockAlone() throws {
    let store = try statusStore()
    let running = try store.addTask(work("Running"), source: .cli)
    let other = try store.addTask(work("Other"), source: .cli)
    try store.startFocus(taskId: running.id)
    try store.setTaskStatus(other.id, .done)
    let snap = try store.snapshot()
    #expect(snap.running?.taskId == running.id)
    #expect(snap.running?.note == nil)
    #expect(snap.tasks.map(\.task.status) == [.active, .done])
}

@Test func aNoteWithNoRunningBlockOfItsTaskIsRefusedNotDropped() throws {
    let store = try statusStore()
    let running = try store.addTask(work("Running"), source: .cli)
    let other = try store.addTask(work("Other"), source: .cli)
    try store.startFocus(taskId: running.id)
    #expect(throws: ThreeError.self) { try store.setTaskStatus(other.id, .done, sessionNote: "Not for the running block") }
    let snap = try store.snapshot()
    #expect(snap.running?.taskId == running.id && snap.running?.note == nil)
    #expect(snap.tasks.map(\.task.status) == [.active, .todo])
}

// MARK: Scheduling

@Test func schedulingADroppedTaskOntoItsOwnDayReopensIt() throws {
    let store = try statusStore()
    let task = try store.addTask(work("Dropped"), source: .app)
    try store.setTaskStatus(task.id, .dropped)
    try store.schedule(task.id, on: .today)
    #expect(try store.snapshot().tasks.first?.task.status == .todo)
}

@Test func reopeningADroppedTaskOnItsOwnDayRespectsTheCap() throws {
    let store = try statusStore()
    let dropped = try store.addTask(work("Dropped"), source: .app)
    for index in 0..<4 { try store.addTask(work("Kept \(index)"), source: .app) }
    try store.setTaskStatus(dropped.id, .dropped)
    try store.addTask(work("Filled the slot"), source: .app)
    #expect(throws: ThreeError.tooManyTasks) { try store.schedule(dropped.id, on: .today) }
    #expect(try store.snapshot().tasks.first { $0.id == dropped.id }?.task.status == .dropped)
}

// MARK: Durations

@Test func durationsRejectSignedParts() {
    for text in ["1h-30m", "1h+30m", "2h-30m", "-1h", "+1h", "1e1h", "+45", "+45m", "-45min", "1h-30"] {
        #expect(QuickAdd.parseMinutes(text) == nil, "\(text)")
    }
    let valid = ["45": 45, "45m": 45, "45min": 45, "1h": 60, "1h30m": 90, "1h30": 90, "1.5h": 90, "2H": 120]
    for (text, minutes) in valid {
        #expect(QuickAdd.parseMinutes(text) == minutes, "\(text)")
    }
}
