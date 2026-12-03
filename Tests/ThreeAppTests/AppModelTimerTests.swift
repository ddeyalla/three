import Foundation
import Testing
import ThreeCore
import UserNotifications
@testable import ThreeApp

@MainActor
private final class TimerFixture {
    let directory: URL
    let store: Store
    let start: Date
    var seconds: TimeInterval = 0
    var pendingRemovals: [String] = []
    var requests: [UNNotificationRequest] = []
    /// Timer requests the notification centre still holds from before this launch.
    var pendingTimers: [String] = []

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("three-app-timer-\(UUID().uuidString)")
        store = try Store(url: directory.appendingPathComponent("db.sqlite"))
        start = Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: 3, hour: 10))!
    }

    var instant: RecoveryInstant {
        RecoveryInstant(date: start.addingTimeInterval(seconds), continuousSeconds: 10000 + seconds, clockID: "timer-boot")
    }

    @discardableResult
    func focus(minutes: Int) throws -> Session {
        let row = try store.addTask(NewTask(title: "Timer focus", category: "Coding", blockMinutes: 45), day: DayKey(start), source: .app)
        return try store.startFocus(taskId: row.id, minutes: minutes, now: start)
    }

    func model() -> AppModel {
        AppModel(store: store, clock: { self.instant }, notifications: TimerNotificationDelivery(
            removePending: { self.pendingRemovals += $0 },
            removeDelivered: { _ in },
            add: { request, _ in self.requests.append(request) },
            pendingTimerIDs: { $0(self.pendingTimers) }
        ), runsSystemEffects: false)
    }

    func cleanup() { try? FileManager.default.removeItem(at: directory) }
}

@Suite @MainActor struct AppModelTimerTests {
    /// `three stop` while Three was closed leaves the ended session's "Time's up" request pending. The first
    /// reconcile after launch removes it and keeps the running session's own request.
    @Test func theFirstReconcileRemovesTimerRequestsLeftByEndedSessions() async throws {
        let fixture = try TimerFixture()
        defer { fixture.cleanup() }
        let ended = try fixture.focus(minutes: 25)
        try fixture.store.stop(now: fixture.start.addingTimeInterval(60))
        let running = try fixture.store.startFocus(taskId: ended.taskId, minutes: 25, now: fixture.start.addingTimeInterval(120))
        fixture.pendingTimers = [ended.id, running.id]
        fixture.seconds = 180
        let model = fixture.model()
        defer { model.shutdown() }
        for _ in 0..<20 where !fixture.pendingRemovals.contains(ended.id) { await Task.yield() }
        #expect(fixture.pendingRemovals.contains(ended.id))
        #expect(!fixture.pendingRemovals.contains(running.id))
        #expect(fixture.requests.map(\.identifier) == [running.id])
        // Only once per launch: later reconciles don't ask again.
        fixture.pendingTimers = [UUID().uuidString]
        fixture.seconds += 1
        model.tick()
        for _ in 0..<5 { await Task.yield() }
        #expect(fixture.pendingRemovals.filter { $0 != ended.id }.isEmpty)
    }

    @Test func onlyTimerRequestsCountAsTimers() throws {
        let fixture = try TimerFixture()
        defer { fixture.cleanup() }
        let session = try fixture.focus(minutes: 25)
        let timer = UNMutableNotificationContent()
        timer.userInfo = TimerNotificationIdentity(session: session).userInfo
        let requests = [
            UNNotificationRequest(identifier: session.id, content: timer, trigger: nil),
            UNNotificationRequest(identifier: "11111111-2222-3333-4444-555555555555", content: UNNotificationContent(), trigger: nil),
            UNNotificationRequest(identifier: "planning.2026-11-03", content: UNNotificationContent(), trigger: nil),
        ]
        #expect(TimerNotificationDelivery.timerIDs(in: requests) == [session.id, "11111111-2222-3333-4444-555555555555"])
    }

    /// The app wakes once at the pause's limit: the stop is persisted then, and the screen shows it.
    @Test func aPauseEndsAtItsLimitInTheApp() throws {
        let fixture = try TimerFixture()
        defer { fixture.cleanup() }
        let session = try fixture.focus(minutes: 25)
        try fixture.store.pause(now: fixture.start.addingTimeInterval(60))
        fixture.seconds = 61
        let model = fixture.model()
        defer { model.shutdown() }
        fixture.seconds = 60 + 15 * 60 - 1
        model.tick()
        #expect(model.running?.id == session.id)
        fixture.seconds = 60 + 15 * 60
        model.tick()
        #expect(model.running == nil)
        let ended = try #require(model.snapshot.sessions.first { $0.id == session.id })
        #expect(ended.endReason == .stopped && ended.endedAt == fixture.start.addingTimeInterval(60 + 15 * 60))
        #expect(model.snapshot.tasks.first?.task.status == .partial)
    }

    @Test func closingAPromptOpenedEarlyStillPromptsAtTheBlocksEnd() throws {
        let fixture = try TimerFixture()
        defer { fixture.cleanup() }
        try fixture.focus(minutes: 25)
        let model = fixture.model()
        defer { model.shutdown() }
        fixture.seconds = 600
        model.tick()
        model.finishEarly()
        #expect(model.reflectionPresentation != nil)
        model.closeReflection()
        #expect(model.reflectionPresentation == nil)
        fixture.seconds = 25 * 60 + 1
        model.tick()
        #expect(model.reflectionPresentation != nil)
        // Closing once the block has ended keeps the timer as it is: no prompt on the next tick.
        model.closeReflection()
        fixture.seconds += 1
        model.tick()
        #expect(model.reflectionPresentation == nil)
        // The same holds for a prompt opened after the end, as Review block in the banner does.
        model.finishEarly()
        #expect(model.reflectionPresentation != nil)
        model.closeReflection()
        fixture.seconds += 1
        model.tick()
        #expect(model.reflectionPresentation == nil)
    }

    @Test func aPauseMadeWhileThreeWasClosedWithdrawsTheTimersPendingBanner() throws {
        let fixture = try TimerFixture()
        defer { fixture.cleanup() }
        let session = try fixture.focus(minutes: 25)
        let scheduledBeforeQuit = TimerNotificationIdentity(session: session)
        try fixture.store.pause(now: fixture.start.addingTimeInterval(60))
        fixture.seconds = 120
        let model = fixture.model()
        defer { model.shutdown() }
        #expect(fixture.pendingRemovals == [session.id])
        #expect(fixture.requests.isEmpty)
        #expect(!model.shouldPresentTimerNotification(scheduledBeforeQuit))
        // The pause lasts; the removal is not repeated every second.
        model.tick()
        fixture.seconds += 1
        model.tick()
        #expect(fixture.pendingRemovals == [session.id])
        // Even past the original end, a paused block's banner stays quiet.
        fixture.seconds = 30 * 60
        #expect(!model.shouldPresentTimerNotification(scheduledBeforeQuit))
    }

    @Test func aFocusBannerPresentsOnlyOnceTheRunningBlockHasEnded() throws {
        let fixture = try TimerFixture()
        defer { fixture.cleanup() }
        let session = try fixture.focus(minutes: 25)
        let model = fixture.model()
        defer { model.shutdown() }
        #expect(fixture.requests.count == 1)
        let request = try #require(fixture.requests.first)
        let identity = try #require(TimerNotificationIdentity(userInfo: request.content.userInfo))
        #expect(identity == TimerNotificationIdentity(session: session))
        fixture.seconds = 600
        #expect(!model.shouldPresentTimerNotification(identity))
        fixture.seconds = 25 * 60
        #expect(model.shouldPresentTimerNotification(identity))
    }
}
