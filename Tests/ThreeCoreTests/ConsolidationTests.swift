import Foundation
import GRDB
import Testing
@testable import ThreeCore

// Pins the behaviour that the shared helpers (commit a plan, carry a task, end a focus block) must keep.

private func consolidationStore() throws -> Store {
    try Store(url: FileManager.default.temporaryDirectory.appendingPathComponent("three-consolidation-\(UUID().uuidString)/db.sqlite"))
}

private func work(_ title: String) -> NewTask {
    NewTask(title: title, category: "Coding", blockMinutes: 30)
}

private let legacyStamp = Date(timeIntervalSince1970: 1_700_000_000)

/// A draft that already carries a `committedAt`, as an old date merge could leave it.
private func legacyDraft(_ store: Store, day: DayKey) throws -> FocusTask {
    let task = try store.addTask(work("Legacy"), day: day, source: .app)
    try store.db.write {
        try $0.execute(sql: "UPDATE dayPlan SET committedAt = ? WHERE day = ?", arguments: [legacyStamp.timeIntervalSince1970, day])
    }
    #expect(try store.snapshot(for: day).plan?.status == .draft)
    return task
}

// MARK: Committing a plan

@Test func committingALegacyDraftKeepsItsStamp() throws {
    let store = try consolidationStore()
    let day = DayKey.today.adding(days: 1)
    _ = try legacyDraft(store, day: day)
    try store.commit(day: day)
    let plan = try #require(try store.snapshot(for: day).plan)
    #expect(plan.status == .committed)
    #expect(plan.committedAt == legacyStamp)
    // A legacy stamp means the commitment predates snapshots, so none is invented.
    #expect(try store.planCommitment(for: day) == nil)
}

@Test func committingALegacyDraftThroughSetPlanKeepsItsStamp() throws {
    let store = try consolidationStore()
    let day = DayKey.today.adding(days: 1)
    _ = try legacyDraft(store, day: day)
    try store.setPlan([work("Replanned")], day: day, source: .mcp, commit: true)
    let plan = try #require(try store.snapshot(for: day).plan)
    #expect(plan.status == .committed)
    #expect(plan.committedAt == legacyStamp)
}

@Test func startingFocusOnALegacyDraftStampsTheStart() throws {
    let store = try consolidationStore()
    let task = try legacyDraft(store, day: .today)
    let now = Date()
    try store.startFocus(taskId: task.id, now: now)
    let plan = try #require(try store.snapshot(for: .today).plan)
    #expect(plan.status == .committed)
    #expect(abs(try #require(plan.committedAt).timeIntervalSince(now)) < 0.01)
    #expect(try store.planCommitment(for: .today) == nil)
}

// MARK: Carrying a task

@Test func carryDestinationsResolveAsEachCallerDid() {
    let today = DayKey("2026-11-10")!
    let past = DayKey("2026-11-05")!
    let future = DayKey("2026-11-20")!
    #expect(CarryDestination.day(future).resolved(sourceDay: past) == future)
    #expect(CarryDestination.dayAfterPlan.resolved(sourceDay: past) == DayKey("2026-11-06"))
    #expect(CarryDestination.dayAfterPlan.resolved(sourceDay: nil) == nil)
    // The CLI's "tomorrow" never lands in the past, and an inbox task goes to the day after today.
    #expect(CarryDestination.tomorrow(today: today).resolved(sourceDay: past) == DayKey("2026-11-11"))
    #expect(CarryDestination.tomorrow(today: today).resolved(sourceDay: future) == DayKey("2026-11-21"))
    #expect(CarryDestination.tomorrow(today: today).resolved(sourceDay: nil) == DayKey("2026-11-11"))
}

@Test func compatibilityCarryWrappersMatchTheDestinations() throws {
    let store = try consolidationStore()
    let day = DayKey.today.adding(days: 1)
    let pushed = try store.addTask(work("Pushed"), day: day, source: .app)
    let accepted = try store.addTask(work("Accepted"), day: day, source: .app)
    let pushCopy = try store.pushToTomorrow(pushed.id)
    let acceptCopy = try store.carryTask(accepted.id, to: day.adding(days: 3))
    #expect(pushCopy.dayPlanId == (try store.snapshot(for: day.adding(days: 1)).plan?.id))
    #expect(acceptCopy.dayPlanId == (try store.snapshot(for: day.adding(days: 3)).plan?.id))
}

// MARK: Ending a focus block

@Test func focusEndingsMapToTheirBreakDecision() {
    #expect(FocusEnding.stop.breakDecision == nil)
    #expect(FocusEnding.stopSkippingBreak.breakDecision == .skipped)
    #expect(FocusEnding.takeBreak.breakDecision == .taken)
    #expect(FocusEnding.startTask("x").breakDecision == .skipped)
}

@Test func focusEndingsComeOnlyFromLegalPairs() throws {
    #expect(try FocusEnding(.stop, breakDecision: nil) == .stop)
    #expect(try FocusEnding(.stop, breakDecision: .skipped) == .stopSkippingBreak)
    #expect(try FocusEnding(.break, breakDecision: nil) == .takeBreak)
    #expect(try FocusEnding(.break, breakDecision: .taken) == .takeBreak)
    #expect(try FocusEnding(.task("x"), breakDecision: nil) == .startTask("x"))
    #expect(try FocusEnding(.task("x"), breakDecision: .skipped) == .startTask("x"))
    #expect(throws: ThreeError.invalid("Start a break to record it as taken.")) { try FocusEnding(.stop, breakDecision: .taken) }
    #expect(throws: ThreeError.invalid("The break decision does not match the continuation.")) {
        try FocusEnding(.break, breakDecision: .skipped)
    }
}

@Test func anIllegalPairStillReportsAMissingTimerFirst() throws {
    let store = try consolidationStore()
    #expect(throws: ThreeError.noRunningSession) {
        try store.finishFocus(outcome: .progress, rating: .okay, note: nil, markTaskDone: false,
                              continuation: .stop, breakDecision: .taken)
    }
}
