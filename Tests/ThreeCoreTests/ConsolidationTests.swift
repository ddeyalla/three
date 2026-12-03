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

// MARK: Edits that read and write in one transaction

@Test func togglingAStepFlipsItEachTime() throws {
    let store = try consolidationStore()
    let task = try store.addTask(work("Stepped"), day: .today, source: .cli)
    let step = try store.addStep(to: task.id, title: "First")
    try store.toggleStep(step.id)
    #expect(try store.snapshot().tasks.first?.steps.first?.done == true)
    try store.toggleStep(step.id)
    #expect(try store.snapshot().tasks.first?.steps.first?.done == false)
    #expect(throws: ThreeError.invalid("No such step.")) { try store.toggleStep("missing") }
}

@Test func addingSeveralTagsIsAllOrNothing() throws {
    let store = try consolidationStore()
    let task = try store.addTask(work("Tagged"), day: .today, source: .cli)
    #expect(throws: ThreeError.invalid("A tag needs a name.")) { try store.addTags(["launch", "@"], to: task.id) }
    #expect(try store.snapshot().tasks.first?.tags.isEmpty == true)
    #expect(try store.tags(includeArchived: true).isEmpty)
    try store.addTags(["launch", "onboarding", "Launch"], to: task.id)
    #expect(Set(try store.snapshot().tasks.first?.tags.map(\.name) ?? []) == ["launch", "onboarding"])
}

private func storedPreferenceCount(_ store: Store) throws -> Int {
    try store.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM preference") ?? 0 }
}

@Test func updatingPreferencesWritesOnlyARealChange() throws {
    let store = try consolidationStore()
    let before = try storedPreferenceCount(store)
    #expect(try store.updatePreferences { _ in } == Preferences())
    #expect(try store.updatePreferences { $0.sessionMinutes = 45 } == Preferences())
    #expect(try storedPreferenceCount(store) == before)

    let saved = try store.updatePreferences { $0.sessionMinutes = 50 }
    #expect(saved.sessionMinutes == 50)
    #expect(try store.preferences() == saved)
    #expect(throws: ThreeError.invalid("That length is out of range.")) {
        try store.updatePreferences { $0.shortBreakMinutes = 0; $0.defaultBlockMinutes = 30 }
    }
    #expect(try store.preferences() == saved)
}

// MARK: Stored preferences

@Test func eachPreferenceKeyKeepsItsCorruptionPolicy() throws {
    let store = try consolidationStore()
    try store.db.write { db in
        for key in ["timer", "planning", "dayClose"] {
            try db.execute(sql: "INSERT INTO preference(key, value) VALUES(?, 'not json') ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                           arguments: [key])
        }
    }
    // Timer defaults fall back; settings that start work on their own refuse to guess.
    #expect(try store.preferences() == Preferences())
    #expect(throws: (any Error).self) { try store.planningSettings() }
    #expect(throws: (any Error).self) { try store.dayCloseSettings() }
    // Saving replaces the unreadable value under the same key.
    try store.setPreferences(Preferences())
    try store.setPlanningSettings(PlanningSettings())
    try store.setDayCloseSettings(DayCloseSettings())
    #expect(try store.planningSettings() == PlanningSettings())
    #expect(try store.dayCloseSettings() == DayCloseSettings())
}

@Test func dailyTimesAreExactlyHoursAndMinutes() {
    for valid in ["00:00", "09:30", "23:59"] { #expect(ClockTime(dailyTime: valid) != nil, "\(valid)") }
    for invalid in ["9:30", "24:00", "12:60", "+9:30", " 9:30", "09:30 ", "0930", "09:3", ""] {
        #expect(ClockTime(dailyTime: invalid) == nil, "\(invalid)")
    }
    #expect(ClockTime(minuteOfDay: 0)?.minutes == 0)
    #expect(ClockTime(minuteOfDay: 1439)?.minutes == 1439)
    #expect(ClockTime(minuteOfDay: 1440) == nil)
    #expect(ClockTime(minuteOfDay: -1) == nil)
}

// MARK: Quick add

@Test func captureSendsTheTaskWhereTheTextOrTheFieldSays() throws {
    let store = try consolidationStore()
    let today = DayKey.today
    let field = today.adding(days: 3)
    let named = try store.capture("Write #writ 45m tomorrow", defaultDay: field, source: .app, today: today)
    #expect(named.day == today.adding(days: 1))
    #expect(named.task.blockMinutes == 45)
    #expect(try store.categories().first { $0.id == named.task.categoryId }?.name == "Writing")

    let fielded = try store.capture("Plain", defaultDay: field, source: .app, today: today)
    #expect(fielded.day == field)
    #expect(fielded.task.blockMinutes == Preferences().defaultBlockMinutes)
    #expect(try store.categories().first?.id == fielded.task.categoryId)

    let inboxed = try store.capture("Later inbox", defaultDay: field, source: .app, today: today)
    #expect(inboxed.day == nil)
    #expect(inboxed.task.dayPlanId == nil)
    #expect(try store.inbox().map(\.task.id) == [inboxed.task.id])
}

@Test func captureTakesTheChosenCategoryAndCurrentDefaults() throws {
    let store = try consolidationStore()
    let admin = try #require(try store.categories().first { $0.name == "Admin" })
    try store.updatePreferences { $0.defaultBlockMinutes = 25 }
    let task = try store.capture("Expenses #writing @money", defaultDay: nil, categoryID: admin.id, source: .cli).task
    #expect(task.categoryId == admin.id)
    #expect(task.blockMinutes == 25)
    #expect(try store.inbox().first?.tags.map(\.name) == ["money"])
}

@Test func captureRefusesBadTextWithoutSavingAnything() throws {
    let store = try consolidationStore()
    #expect(throws: ThreeError.invalid("A task needs a title.")) { try store.capture("   ", defaultDay: nil, source: .cli) }
    #expect(throws: ThreeError.invalid("A task needs a title.")) { try store.capture("#coding 30m", defaultDay: nil, source: .cli) }
    #expect(throws: ThreeError.invalid("Blocks are 5 to 480 minutes.")) { try store.capture("Tiny @new 2m", defaultDay: nil, source: .cli) }
    #expect(try store.inbox().isEmpty)
    #expect(try store.tags(includeArchived: true).isEmpty)
}
