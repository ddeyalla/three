import Foundation
import GRDB
import Testing
import ThreeCore
import UserNotifications
@testable import ThreeApp

/// Counts write transactions the app's own Store opens, by tracing BEGIN on the pool's single writer connection.
private final class WriteCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }

    init(_ store: Store) {
        store.db.writeWithoutTransaction { db in
            db.trace { [self] event in
                guard event.description.hasPrefix("BEGIN") else { return }
                lock.withLock { count += 1 }
            }
        }
    }
}

@MainActor
private final class BudgetFixture {
    let directory: URL
    let url: URL
    let store: Store
    let start: Date
    var seconds: TimeInterval = 0
    var pendingRemovals: [String] = []
    var pendingIdentifiers: [String] = []

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("three-budget-\(UUID().uuidString)")
        url = directory.appendingPathComponent("db.sqlite")
        store = try Store(url: url)
        start = Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: 3, hour: 10))!
    }

    var instant: RecoveryInstant {
        RecoveryInstant(date: start.addingTimeInterval(seconds), continuousSeconds: 10000 + seconds, clockID: "budget-boot")
    }

    func model() -> AppModel {
        AppModel(store: store, clock: { self.instant }, notifications: TimerNotificationDelivery(
            removePending: { self.pendingRemovals += $0 },
            removeDelivered: { _ in },
            add: { _, _ in }
        ), runsSystemEffects: false)
    }

    func cleanup() { try? FileManager.default.removeItem(at: directory) }
}

@Suite @MainActor struct ReloadBudgetTests {
    /// A quiet minute with scheduled planning off writes nothing.
    @Test func anIdleMinuteOpensNoWriteTransaction() throws {
        let fixture = try BudgetFixture()
        defer { fixture.cleanup() }
        _ = try fixture.store.addTask(NewTask(title: "Quiet", category: "Coding", blockMinutes: 45), day: DayKey(fixture.start), source: .app)
        let model = fixture.model()
        defer { model.shutdown() }
        let writes = WriteCounter(fixture.store)
        for _ in 0..<60 {
            fixture.seconds += 1
            model.tick()
        }
        print("BUDGET idle writes per minute:", writes.value)
        #expect(writes.value == 0)
    }

    /// A paused session sits idle for a minute without a write, then its expiry writes once.
    @Test func aPausedMinuteOpensNoWriteTransaction() throws {
        let fixture = try BudgetFixture()
        defer { fixture.cleanup() }
        let row = try fixture.store.addTask(NewTask(title: "Paused", category: "Coding", blockMinutes: 45), day: DayKey(fixture.start), source: .app)
        try fixture.store.startFocus(taskId: row.id, minutes: 25, now: fixture.start)
        try fixture.store.pause(now: fixture.start.addingTimeInterval(60))
        fixture.seconds = 61
        let model = fixture.model()
        defer { model.shutdown() }
        let writes = WriteCounter(fixture.store)
        for _ in 0..<60 {
            fixture.seconds += 1
            model.tick()
        }
        print("BUDGET paused writes per minute:", writes.value)
        #expect(writes.value == 0)
    }

    /// The minute a pause reaches its limit costs one write: the stop, persisted at the limit.
    @Test func aPauseExpiringWritesOnce() throws {
        let fixture = try BudgetFixture()
        defer { fixture.cleanup() }
        let row = try fixture.store.addTask(NewTask(title: "Paused", category: "Coding", blockMinutes: 45), day: DayKey(fixture.start), source: .app)
        try fixture.store.startFocus(taskId: row.id, minutes: 25, now: fixture.start)
        try fixture.store.pause(now: fixture.start.addingTimeInterval(60))
        fixture.seconds = 60 + 15 * 60 - 30
        let model = fixture.model()
        defer { model.shutdown() }
        let writes = WriteCounter(fixture.store)
        let reloads = model.reloadCount
        for _ in 0..<60 {
            fixture.seconds += 1
            model.tick()
        }
        print("BUDGET writes in the minute a pause expires:", writes.value)
        #expect(writes.value == 1)
        #expect(model.reloadCount - reloads == 1)
        #expect(model.running == nil)
        // The app's own signal for that write doesn't reload again.
        model.changeSignalReceived()
        #expect(model.reloadCount - reloads == 1)
    }

    /// An action reloads once, and its own change signal doesn't reload again.
    @Test func aLocalActionReloadsOnce() throws {
        let fixture = try BudgetFixture()
        defer { fixture.cleanup() }
        _ = try fixture.store.addTask(NewTask(title: "Local", category: "Coding", blockMinutes: 45), day: DayKey(fixture.start), source: .app)
        let model = fixture.model()
        defer { model.shutdown() }
        let before = model.reloadCount
        model.perform { try fixture.store.addTask(NewTask(title: "Another", category: "Coding", blockMinutes: 30), day: DayKey(fixture.start), source: .app) }
        // The Darwin notification for that write arrives after perform has already reloaded.
        model.changeSignalReceived()
        print("BUDGET reloads per local action:", model.reloadCount - before)
        #expect(model.reloadCount - before == 1)
        #expect(model.snapshot.tasks.map(\.task.title) == ["Local", "Another"])
    }

    /// A write from another process (the CLI, MCP or the browser host) reloads exactly once.
    @Test func anExternalChangeReloadsOnce() throws {
        let fixture = try BudgetFixture()
        defer { fixture.cleanup() }
        let model = fixture.model()
        defer { model.shutdown() }
        let cli = try Store(url: fixture.url)
        _ = try cli.addTask(NewTask(title: "From the CLI", category: "Coding", blockMinutes: 30), day: DayKey(fixture.start), source: .cli)
        let before = model.reloadCount
        model.changeSignalReceived()
        model.changeSignalReceived()
        print("BUDGET reloads per external change:", model.reloadCount - before)
        #expect(model.reloadCount - before == 1)
        #expect(model.snapshot.tasks.map(\.task.title) == ["From the CLI"])
    }
}
