import Foundation
import Observation
import ThreeCore
import UserNotifications

/// Keeps the one pending timer notification in step with the running session, whoever changed it.
@MainActor
@Observable
final class TimerNotificationScheduler {
    /// Why the reminder for the running block couldn't be scheduled, or why a tapped one was stale.
    var error: String?

    @ObservationIgnored private let delivery: TimerNotificationDelivery
    @ObservationIgnored private var scheduled: (id: String, end: Date)?
    @ObservationIgnored private var revision = 0
    /// The session whose pending request was last removed because it must not be scheduled, so a long pause
    /// doesn't remove it again every second.
    @ObservationIgnored private var withdrawnSessionID: String?
    /// Whether the first reconcile has asked for timer requests left from before launch.
    @ObservationIgnored private var sweptStaleTimers = false
    /// The running session's id at the moment the pending list arrives.
    @ObservationIgnored var runningSessionID: () -> String? = { nil }

    init(delivery: TimerNotificationDelivery) {
        self.delivery = delivery
    }

    /// `suspended` is whether sleep recovery holds the running session; its reminder waits until that's resolved.
    func reconcile(running: Session?, taskTitle: String?, nextTask: TaskRow?, suspended: Bool, now: Date) {
        if !sweptStaleTimers {
            // A request left by a session that ended while Three was closed (`three stop`, an expired pause) would
            // still fire as "Time's up". Once per launch, drop every timer request that isn't the running session's.
            sweptStaleTimers = true
            delivery.pendingTimerIDs { [weak self] ids in
                Task { @MainActor in self?.removeStaleTimers(ids) }
            }
        }
        guard let running, !running.isPaused, !suspended, running.remaining(at: now) > 0 else {
            var stale: [String] = []
            if let scheduled {
                stale.append(scheduled.id)
                self.scheduled = nil
                revision += 1
            }
            // A request from before launch, such as one left by a pause made while Three was closed, would still
            // fire. Remove the session's own request once, not on every tick.
            if let running, withdrawnSessionID != running.id, !stale.contains(running.id) { stale.append(running.id) }
            if !stale.isEmpty { delivery.removePending(stale) }
            withdrawnSessionID = running?.id
            return
        }
        withdrawnSessionID = nil
        if let s = scheduled, s.id == running.id, s.end == running.plannedEnd { return }
        let content = UNMutableNotificationContent()
        content.userInfo = TimerNotificationIdentity(session: running).userInfo
        if running.kind == .focus {
            content.categoryIdentifier = TimerNotificationRoute.focusCategory
            content.title = "Time's up: \(taskTitle ?? "focus block")"
            content.body = "How did it go?"
        } else {
            content.categoryIdentifier = TimerNotificationRoute.breakCategory
            content.title = "Break's over"
            content.body = nextTask.map { "Next: \($0.task.title) (\($0.task.blockMinutes)m)" } ?? "Nice work today."
        }
        content.sound = .default
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, running.plannedEnd.timeIntervalSince(now)), repeats: false)
        if let old = scheduled { delivery.removePending([old.id]) }
        let id = running.id, end = running.plannedEnd
        revision += 1
        let revision = revision
        scheduled = (running.id, running.plannedEnd)
        delivery.add(UNNotificationRequest(identifier: id, content: content, trigger: trigger)) { [weak self] message in
            Task { @MainActor in
                guard let self, self.scheduled?.id == id, self.scheduled?.end == end, self.revision == revision else { return }
                self.error = message.map { "Timer reminder could not be scheduled. \($0)" }
            }
        }
    }

    /// Withdraws pending and delivered reminders for sessions whose recovery state changed.
    func invalidate(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        let sorted = ids.sorted()
        delivery.removePending(sorted)
        delivery.removeDelivered(sorted)
        if let scheduled, ids.contains(scheduled.id) {
            self.scheduled = nil
            revision += 1
        }
    }

    /// Forgets the scheduled reminder so the next reconcile schedules it again.
    func retry() {
        if let old = scheduled {
            delivery.removePending([old.id])
        }
        revision += 1
        scheduled = nil
        error = nil
    }

    /// Decided when the pending list arrives, not at launch: the running session's own request stays.
    private func removeStaleTimers(_ ids: [String]) {
        let keep = Set([runningSessionID(), scheduled?.id].compactMap { $0 })
        let stale = ids.filter { !keep.contains($0) }
        if !stale.isEmpty { delivery.removePending(stale) }
    }
}
