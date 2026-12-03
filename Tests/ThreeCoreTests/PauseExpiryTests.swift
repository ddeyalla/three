import Foundation
import GRDB
import notify
import Testing
@testable import ThreeCore

/// PRODUCT §6: a pause that reaches 15 minutes ends the session as stopped, effective 15 minutes after the pause,
/// with the paused time counted up to that moment. Every reader sees it, with or without the app.
@Suite struct PauseExpiryTests {
    private let day = DayKey("2026-11-10")!
    private var t0: Date { day.startDate.addingTimeInterval(10 * 3600) }
    private var pausedAt: Date { t0.addingTimeInterval(600) }
    private var expiry: Date { pausedAt.addingTimeInterval(15 * 60) }

    private func pausedStore(_ url: URL? = nil) throws -> (Store, FocusTask, Session) {
        let url = url ?? FileManager.default.temporaryDirectory.appendingPathComponent("three-pause-\(UUID().uuidString)/db.sqlite")
        let store = try Store(url: url)
        let task = try store.addTask(NewTask(title: "Paused work", category: "Coding", blockMinutes: 60), day: day, source: .app)
        let session = try store.startFocus(taskId: task.id, minutes: 25, now: t0)
        try store.pause(now: pausedAt)
        return (store, task, session)
    }

    private func saved(_ store: Store, _ id: String) throws -> Session {
        try store.db.read { try #require(try Session.fetchOne($0, key: id)) }
    }

    private func status(_ store: Store, _ id: String) throws -> TaskStatus {
        try store.db.read { try #require(try FocusTask.fetchOne($0, key: id)).status }
    }

    @Test func aPauseEndsAsStoppedAtExactlyFifteenMinutes() throws {
        let (store, task, session) = try pausedStore()
        #expect(session.pauseExpiry == nil)
        #expect(try store.snapshot(for: day, now: expiry.addingTimeInterval(-0.001)).running?.isPaused == true)
        #expect(try store.snapshot(for: day, now: expiry).running == nil)
        let ended = try saved(store, session.id)
        #expect(ended.endedAt == expiry)
        #expect(ended.endReason == .stopped)
        #expect(ended.pausedAt == nil && ended.pausedSeconds == 15 * 60)
        #expect(ended.elapsed(at: expiry.addingTimeInterval(3600)) == 600)
        #expect(ended.outcome == nil && !ended.reflectionPending)
        // The same as `three stop`: the task is left partial, open for another block.
        #expect(try status(store, task.id) == .partial)
    }

    @Test func aPauseReadAtFifteenMinutesAndOneSecondEndsAtItsLimit() throws {
        let (store, _, session) = try pausedStore()
        #expect(try store.snapshot(for: day, now: expiry.addingTimeInterval(1)).running == nil)
        let ended = try saved(store, session.id)
        #expect(ended.endedAt == expiry)
        #expect(ended.pausedSeconds == 15 * 60)
        #expect(ended.elapsed(at: expiry.addingTimeInterval(3600)) == 600)
    }

    @Test func resumingAtFourteenFiftyNineKeepsTheSession() throws {
        let (store, _, session) = try pausedStore()
        try store.resume(now: pausedAt.addingTimeInterval(899))
        let resumed = try saved(store, session.id)
        #expect(resumed.isRunning && !resumed.isPaused && resumed.pausedSeconds == 899)
        // Running again, so the old pause no longer expires anything.
        let later = expiry.addingTimeInterval(600)
        #expect(try store.snapshot(for: day, now: later).running?.id == session.id)
        #expect(try saved(store, session.id).isRunning)
    }

    @Test func timerWritesAfterTheLimitSeeNothingRunning() throws {
        let (store, task, session) = try pausedStore()
        let after = expiry.addingTimeInterval(5)
        #expect(throws: ThreeError.noRunningSession) { try store.resume(now: after) }
        #expect(throws: ThreeError.noRunningSession) { try store.stop(now: after) }
        #expect(throws: ThreeError.noRunningSession) { try store.extend(minutes: 5, now: after) }
        // A new block starts instead of "already running", and the old one ended at its limit, not now.
        let next = try store.startFocus(taskId: task.id, minutes: 25, now: after)
        #expect(next.id != session.id)
        #expect(try saved(store, session.id).endedAt == expiry)
    }

    /// A timer write that finds nothing running still keeps the end it settled: its refusal can't roll that back.
    @Test func aRefusedTimerWriteStillPersistsTheEnd() throws {
        let (store, _, session) = try pausedStore()
        #expect(throws: ThreeError.noRunningSession) { try store.resume(now: expiry.addingTimeInterval(5)) }
        let row = try saved(store, session.id)
        #expect(row.endedAt == expiry && row.endReason == .stopped)
    }

    /// Writes that use the real clock settle first too, and never write back a task as it was before the settle.
    @Test func movingATaskAfterItsPauseEndedKeepsItPartial() throws {
        let (store, task, _) = try pausedStore()
        try store.schedule(task.id, on: nil)
        #expect(try status(store, task.id) == .partial)
    }

    /// The off-main loaders behind History, Trends and Tags settle first too, and read what their sync twins read.
    @Test func reportLoadersEndAPausePastItsLimit() async throws {
        let after = expiry.addingTimeInterval(30)
        let (history, _, first) = try pausedStore()
        let loaded = try await history.loadHistoryReport(from: day, through: day, now: after)
        #expect(try saved(history, first.id).endedAt == expiry)
        #expect(loaded.days.flatMap(\.sessions).first?.session.endedAt == expiry)
        #expect(try loaded == history.historyReport(from: day, through: day, now: after))

        let (stats, _, second) = try pausedStore()
        let report = try await stats.loadStats(from: day, through: day, now: after)
        #expect(try saved(stats, second.id).endedAt == expiry)
        #expect(try report == stats.stats(from: day, through: day, now: after))
        await #expect(throws: ThreeError.self) { try await stats.loadStats(through: day.adding(days: 1), now: after) }

        let (tags, _, third) = try pausedStore()
        _ = try await tags.loadTagSummaries(now: after)
        #expect(try saved(tags, third.id).endedAt == expiry)
    }

    @Test func aSecondStoreOnTheSameFileSeesTheSessionEnded() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("three-pause-\(UUID().uuidString)/db.sqlite")
        let (app, task, session) = try pausedStore(url)
        try app.addBlockRule(.domain(BlockDomain(parsing: "example.com")))
        let cli = try Store(url: url)
        // Before the limit both agree it is paused.
        let before = expiry.addingTimeInterval(-1)
        #expect(try cli.snapshot(for: day, now: before).running?.isPaused == true)
        #expect(try cli.blockPolicy(now: before).focus?.sessionId == session.id)
        #expect(try app.snapshot(for: day, now: before).running?.id == session.id)
        // After it, every read path in the other process agrees it ended: status, blocking, day close, history.
        let after = expiry.addingTimeInterval(30)
        #expect(try cli.blockPolicy(now: after).focus == nil)
        #expect(try cli.snapshot(for: day, now: after).running == nil)
        #expect(try app.snapshot(for: day, now: after).running == nil)
        #expect(try app.history(from: day, through: day).first { $0.id == session.id }?.endReason == .stopped)
        #expect(try cli.historyReport(from: day, through: day, now: after).days.flatMap(\.sessions).first?.session.endedAt == expiry)
        try app.commit(day: day)
        if case .deferred(.focus) = try cli.dayCloseStatus(for: day, now: after) { Issue.record("An expired pause still holds the day open") }
        #expect(try status(app, task.id) == .partial)
    }

    @Test func readersInEveryProcessSettleWithoutTheApp() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("three-pause-\(UUID().uuidString)/db.sqlite")
        let (_, _, session) = try pausedStore(url)
        let host = try Store(url: url)
        // The browser host only ever reads the block status; that read alone persists the stop.
        _ = try host.blockStatus(now: expiry.addingTimeInterval(1))
        let other = try Store(url: url)
        let row = try other.db.read { try #require(try Session.fetchOne($0, key: session.id)) }
        #expect(row.endedAt == expiry && row.endReason == .stopped)
    }

    @Test func aPausedBreakEndsTheSameWay() throws {
        let store = try Store(url: FileManager.default.temporaryDirectory.appendingPathComponent("three-pause-\(UUID().uuidString)/db.sqlite"))
        let rest = try store.startBreak(minutes: 5, now: t0)
        try store.pause(now: t0.addingTimeInterval(60))
        #expect(try store.snapshot(for: day, now: t0.addingTimeInterval(60 + 15 * 60)).running == nil)
        let ended = try saved(store, rest.id)
        #expect(ended.endReason == .stopped && ended.endedAt == t0.addingTimeInterval(60 + 15 * 60))
    }

    /// Day close runs on a timer and signals only when it closes a day. Ending a pause inside it is still a change,
    /// so other processes must hear about it.
    @Test func settlingInsideAQuietTimerWriteStillSignals() throws {
        let (store, _, session) = try pausedStore()
        var token: Int32 = 0
        let queue = DispatchQueue(label: "pause-expiry-signal")
        let posted = DispatchSemaphore(value: 0)
        #expect(notify_register_dispatch(ChangeSignal.name(for: store.db.path), &token, queue) { _ in posted.signal() } == 0)
        defer { notify_cancel(token) }
        let batch = try store.closeEligibleDays(now: expiry.addingTimeInterval(1))
        #expect(batch.attempts.allSatisfy { if case .closed = $0.result { false } else { true } })
        #expect(try saved(store, session.id).endReason == .stopped)
        #expect(posted.wait(timeout: .now() + 2) == .success)
    }

    @Test func scheduledPlanningIsNotHeldByAnExpiredPause() throws {
        let (store, _, _) = try pausedStore()
        var settings = PlanningSettings()
        settings.enabled = true
        settings.localTime = "00:01"
        try store.setPlanningSettings(settings)
        let next = day.adding(days: 1).startDate.addingTimeInterval(3600)
        #expect(try store.claimPlanningRun(trigger: .scheduled, now: next) != nil)
    }

    /// Recovery tracking happens when the stop is noticed, so a gap observed after the limit doesn't read as the
    /// clock going backwards.
    @Test func settlingDuringAnObservedGapKeepsTheClockReliable() throws {
        let (store, _, session) = try pausedStore()
        func at(_ date: Date) -> RecoveryInstant {
            RecoveryInstant(date: date, continuousSeconds: 10000 + date.timeIntervalSince(t0), clockID: "pause-boot")
        }
        try store.observeRecovery(.began(.lock), at: at(pausedAt.addingTimeInterval(60)))
        try store.observeRecovery(.began(.sleep), at: at(expiry.addingTimeInterval(300)))
        _ = try store.snapshot(for: day, now: expiry.addingTimeInterval(400))
        #expect(try saved(store, session.id).endedAt == expiry)
        #expect(try store.recoveryStatus().observing?.clockReliable == true)
    }
}
