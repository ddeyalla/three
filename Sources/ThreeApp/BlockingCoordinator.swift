import AppKit
import Observation
import ThreeCore

/// The blocker as this Mac enforces it: the state every surface reads, the app hiding and the overlay, and the
/// blocking writes Settings makes. It re-reads the Store on every change, at the policy's next change and every
/// few seconds, since browser heartbeats are written silently.
@MainActor
@Observable
final class BlockingCoordinator {
    private(set) var state: BlockingState

    @ObservationIgnored private let store: Store
    @ObservationIgnored private let clock: () -> Date
    @ObservationIgnored private let runsSystemEffects: Bool
    @ObservationIgnored let overlay: BlockOverlayController
    @ObservationIgnored let appBlocker: AppBlocker
    /// Where a failed read goes; AppModel shows it.
    @ObservationIgnored var reportError: (String) -> Void = { _ in }

    /// Browser heartbeats are written silently, so connections are re-read this often even when nothing else changes.
    private static let recheck: TimeInterval = 15

    init(store: Store, clock: @escaping () -> Date, runsSystemEffects: Bool) throws {
        self.store = store
        self.clock = clock
        self.runsSystemEffects = runsSystemEffects
        let now = clock()
        state = BlockingState(status: try store.blockStatus(now: now), now: now)
        let overlay = BlockOverlayController(store: store)
        let appBlocker = AppBlocker(store: store, overlay: overlay)
        self.overlay = overlay
        self.appBlocker = appBlocker
        appBlocker.currentState = { [weak self] in self?.state }
        appBlocker.failuresChanged = { [weak self] ids in self?.state.failedAppRuleIDs = ids }
        overlay.returnToWork = { [weak appBlocker] in appBlocker?.returnToWork() }
        // Weak: the app blocker holds the overlay, so a strong capture here would keep both alive.
        overlay.granted = { [weak self, weak appBlocker] rule in
            guard let self else { return }
            refresh()
            if rule.bundleID != nil { appBlocker?.release(rule) }
        }
    }

    func start() { appBlocker.start() }

    func stop() {
        appBlocker.stop()
        overlay.dismiss()
    }

    /// When the state must be read again even if nothing signals a change.
    var refreshDue: Date {
        min(state.policy.nextChange ?? .distantFuture, state.now.addingTimeInterval(Self.recheck))
    }

    /// Re-reads the blocker and applies it: hides apps now in force and closes an overlay whose rule no longer is.
    func refresh() {
        NSTimeZone.resetSystemTimeZone()
        let at = clock()
        do {
            state = BlockingState(status: try store.blockStatus(now: at, calendar: .current), now: at,
                                  failedAppRuleIDs: appBlocker.failedRuleIDs)
        } catch {
            reportError(error.localizedDescription)
            return
        }
        if runsSystemEffects {
            appBlocker.enforce(state)
            overlay.reconcile(with: state)
        }
    }

    /// Runs a blocking write, then re-reads and applies the blocker whether the write succeeded or not.
    @discardableResult
    func change<T>(_ write: (Store) throws -> T) rethrows -> T {
        defer { refresh() }
        return try write(store)
    }

    /// Opens the panel where a person asks for one rule for five minutes. Only ever from Three's own UI. The menu that
    /// offered the rule may have been drawn before blocking ended, the rule opened or a broader rule arrived.
    func requestUnblock(_ rule: BlockRule) {
        refresh()
        guard let rule = state.availableRule(id: rule.id) else { return }
        overlay.present(.init(rule: rule, appName: rule.bundleID == nil ? nil : rule.name), mode: .unblock)
    }
}
