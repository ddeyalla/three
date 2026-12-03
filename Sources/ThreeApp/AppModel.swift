import AppKit
import Observation
import SwiftUI
import ThreeCore
import UserNotifications
import notify

/// The app's single source of UI state: the latest snapshot plus a 1 Hz clock.
/// It also owns the side effects other processes can't: notifications, sounds, the reflection panel.
@MainActor
@Observable
final class AppModel {
    let store: Store
    let planning: PlanningController
    let recovery: SleepRecoveryController
    let setup = NativeSetup()
    private(set) var snapshot: DaySnapshot
    /// The database's data revision as of the last reload. It changes only when data changes, so the Review
    /// sheet and Tags key their reads on it rather than on every reload.
    private(set) var revision: Int64 = 0
    private(set) var now = Date()
    var error: String?
    private(set) var notificationError: String?
    /// Minutes dragged on the dial while idle; nil follows the selected task.
    var dialOverride: Int?
    var selectedTaskId: String?
    private(set) var inbox: [TaskRow] = []
    /// Open tasks from days before today, awaiting Accept or Dismiss. Never also in `inbox`.
    private(set) var carryover: [TaskRow] = []
    private(set) var upcoming: [DaySnapshot] = []
    private(set) var logbook: [LoggedDay] = []
    /// Tag names for the task menus. The Tags list reads the time per tag itself, off the main thread.
    private(set) var liveTags: [Tag] = []
    private(set) var deferredReflections: [DeferredReflection] = []
    private(set) var dayCloses: [DayCloseSummary] = []
    /// The day shown in the Review sheet's Day section. Setting a day opens the sheet there;
    /// nil shows the most recent closed day.
    var reviewingDay: DayKey? {
        didSet { if reviewingDay != nil { reviewSection = .day } }
    }
    /// The Review sheet (Day · History · Trends) is open on this section; nil when closed.
    var reviewSection: ReviewSection?
    var reviewingRecovery = false
    private(set) var reflectionPresentation: ReflectionPresentation?
    var destination: Destination = .today
    /// The card opened in place in Inbox, Upcoming or Done, or the tag opened in Tags.
    var expandedTaskId: String?
    /// Bumped by `requestQuickAdd` when the list on screen stays; its field claims the pending request.
    /// A list that appears instead claims `quickAddPending` on appear.
    var quickAddRequest = 0
    var quickAddPending = false
    /// The blocker as this Mac enforces it, re-read on every change, at the policy's next change and every few seconds.
    private(set) var blocking: BlockingState
    /// The Settings tab to show, so Blocking Settings… can open it there.
    var settingsTab: SettingsTab = .timer
    /// Set by the menu bar's Set Up Chrome…; the Blocking tab claims it and opens the setup sheet.
    var chromeSetupRequested = false

    @ObservationIgnored private var signalToken: Int32 = 0
    @ObservationIgnored private var ticker: Timer?
    /// The block (session + planned length) whose end already opened the panel.
    /// Extending changes the length, which re-arms it, whoever extended.
    @ObservationIgnored private var reflectedBlock: String?
    @ObservationIgnored private var scheduledNotification: (id: String, end: Date)?
    @ObservationIgnored private var notificationRevision = 0
    /// The session whose pending request was last removed because it must not be scheduled, so a long pause
    /// doesn't remove it again every second.
    @ObservationIgnored private var withdrawnSessionID: String?
    /// Whether the first reconcile has asked for timer requests left from before launch.
    @ObservationIgnored private var sweptStaleTimers = false
    @ObservationIgnored private var reflectionNote = ""
    @ObservationIgnored lazy var reflection = ReflectionPanelController(model: self)
    @ObservationIgnored lazy var appBlocker = AppBlocker(model: self)
    @ObservationIgnored lazy var blockOverlay = BlockOverlayController(model: self)
    @ObservationIgnored private var systemObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var closeCursor: DayKey?
    @ObservationIgnored private var nextCloseCheck = Date.distantPast
    @ObservationIgnored private let clock: () -> RecoveryInstant
    @ObservationIgnored private let notifications: TimerNotificationDelivery
    @ObservationIgnored private let runsSystemEffects: Bool
    @ObservationIgnored private var suspendedReflectionID: String?
    /// How many full reloads ran, for tests that hold the app to one reload per change.
    @ObservationIgnored private(set) var reloadCount = 0
    /// When the running session's pause reaches its limit and ends (PRODUCT §6). The tick compares the clock with
    /// this in memory and reloads once when it passes; the reload's read persists the stop. Nil when nothing is paused.
    @ObservationIgnored private var pauseDeadline: Date?

    init(store suppliedStore: Store? = nil, clock: @escaping () -> RecoveryInstant = RecoverySystemClock.now,
         notifications: TimerNotificationDelivery = .system, runsSystemEffects: Bool = true) {
        var loadedRevision: Int64 = 0
        self.clock = clock
        self.notifications = notifications
        self.runsSystemEffects = runsSystemEffects
        let date = clock().date
        now = date
        do {
            store = try suppliedStore ?? Store()
            recovery = SleepRecoveryController(store: store, clock: clock)
            if runsSystemEffects { recovery.start() }
            else { recovery.receive(.relaunched) }
            planning = try PlanningController(store: store)
            if !recovery.needsRetry {
                let closes = try store.closeEligibleDays(now: date)
                closeCursor = closes.nextAfter
            }
            nextCloseCheck = date.addingTimeInterval(60)
            try store.settleExpiredPause(now: date)
            loadedRevision = try store.dataRevision()
            snapshot = try store.snapshot(for: DayKey(date), now: date)
            inbox = try store.inbox()
            carryover = try store.carryover(before: DayKey(date))
            upcoming = try store.upcoming(now: date)
            logbook = try store.logbook()
            liveTags = try store.tags()
            deferredReflections = try store.deferredReflections()
            dayCloses = try store.recentDayCloses()
            blocking = BlockingState(status: try store.blockStatus(now: date), now: date)
        } catch {
            fatalError("Three can't open its database: \(error)")
        }
        revision = loadedRevision
        pauseDeadline = snapshot.running?.pauseExpiry
        // THREE_OPEN=inbox|upcoming|done|tags opens on that view, and day|history|trends opens
        // the Review sheet there, for screenshots and scripts. Anything else stays on Today.
        if let open = ProcessInfo.processInfo.environment["THREE_OPEN"] {
            if let d = Destination(rawValue: open) { destination = d }
            reviewSection = ReviewSection(rawValue: open)
        }
        recovery.didChange = { [weak self] affectedIDs in
            guard let self else { return }
            var ids = affectedIDs
            if self.recovery.needsRetry, let running = self.running, running.kind == .focus { ids.insert(running.id) }
            self.invalidateRecovery(ids)
            self.reload()
        }
        var affected = recovery.status?.unresolvedSessionIDs ?? []
        if recovery.needsRetry, let running, running.kind == .focus { affected.insert(running.id) }
        invalidateRecovery(affected)
        reconcile()
        guard runsSystemEffects else { return }
        signalToken = ChangeSignal.observe(databasePath: store.db.path) { [weak self] in self?.changeSignalReceived() }
        let ticker = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(ticker, forMode: .common)
        self.ticker = ticker
        systemObservers = [NotificationCenter.default.addObserver(
            forName: .NSSystemTimeZoneDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }]
        appBlocker.start()
        refreshBlocking()
        planning.check(now: now)
    }

    isolated deinit { shutdown() }

    func shutdown() {
        recovery.stop()
        if signalToken != 0 { notify_cancel(signalToken); signalToken = 0 }
        ticker?.invalidate()
        ticker = nil
        systemObservers.forEach { NotificationCenter.default.removeObserver($0) }
        systemObservers = []
    }

    var hasRecoveryNotice: Bool { !recovery.reviews.isEmpty || recovery.error != nil }

    func reviewRecovery() {
        closeReview()
        reviewingRecovery = true
    }

    /// Opens the Review sheet on a section. The Day section starts on the most recent closed day.
    func openReview(_ section: ReviewSection) {
        reviewSection = section
    }

    func closeReview() {
        reviewSection = nil
        reviewingDay = nil
    }

    private func invalidateRecovery(_ affectedIDs: Set<String>) {
        guard !affectedIDs.isEmpty else { return }
        let ids = affectedIDs.sorted()
        notifications.removePending(ids)
        notifications.removeDelivered(ids)
        if let scheduledNotification, affectedIDs.contains(scheduledNotification.id) {
            self.scheduledNotification = nil
            notificationRevision += 1
        }
        if let running, affectedIDs.contains(running.id) { reflectedBlock = nil }
    }

    // MARK: Derived

    var running: Session? { snapshot.running }
    var runningTask: TaskRow? { snapshot.runningTask }

    var selectedTask: TaskRow? {
        guard !isTodayClosed else { return nil }
        return snapshot.tasks.first { $0.id == selectedTaskId && $0.task.status.isOpen } ?? snapshot.nextTask
    }

    var isTodayClosed: Bool { snapshot.plan?.status == .closed }

    /// The colour of whatever the timer is about.
    var accent: Color {
        if let running, running.kind == .break { return Theme.idle }
        return (runningTask ?? selectedTask)?.category.color ?? Theme.idle
    }

    var remaining: TimeInterval? { running.map { $0.remaining(at: now) } }

    /// Today's list in the order `Store.moveTask` counts: every task except dropped ones.
    var todayRows: [TaskRow] { snapshot.tasks.filter { $0.task.status != .dropped } }

    /// "2 of 3 done", "1h 28m focused": the day so far, for Today's summary and Now's all-done state.
    var dayProgress: [String] {
        var parts: [String] = []
        if snapshot.activeTaskCount > 0 { parts.append("\(snapshot.doneCount) of \(snapshot.activeTaskCount) done") }
        let focus = snapshot.focusSeconds(at: now)
        if focus >= 60 { parts.append("\(Format.duration(focus)) focused") }
        return parts
    }

    /// What Start would run for: the dragged value, else the task's block left, capped at a session.
    var dialMinutes: Int {
        if let dialOverride { return dialOverride }
        guard let row = selectedTask else { return snapshot.preferences.sessionMinutes }
        let left = Int((row.blockSeconds - row.focusedSeconds) / 60)
        return left >= 5 ? min(left, snapshot.preferences.sessionMinutes) : snapshot.preferences.sessionMinutes
    }

    // MARK: Loop

    func tick() {
        now = clock().date
        // A paused session ends at its limit: one reload at that moment, no read or write on the other ticks.
        if let deadline = pauseDeadline, now >= deadline {
            pauseDeadline = nil
            reload()
        }
        if refreshRecovery() { reload(checkClose: false) }
        if runsSystemEffects { planning.poll(now: now) }
        if snapshot.day != DayKey(now) { reload() }
        if now >= nextCloseCheck || now < nextCloseCheck.addingTimeInterval(-60) {
            if checkDayClose(at: now) { reload(checkClose: false) }
        }
        // A clock set back by more than a tick leaves the last policy in the future, so read it again.
        if now >= blockingRefreshDue || now < blocking.now.addingTimeInterval(-1) { refreshBlocking() }
        try? store.finishBreakIfDue(now: now)
        reconcile()
        reconcileReflection()
        if case .live(let prompt, _) = reflectionPresentation?.content, !recovery.suspendsReconciliation(for: running), now >= prompt.deadline {
            do {
                if try store.deferReflection(prompt, note: reflectionNote, now: now) { hideReflection() }
                reload()
            } catch {
                self.error = error.localizedDescription
            }
        }
        if let running, running.kind == .focus, !running.isPaused, !recovery.suspendsReconciliation(for: running),
           running.remaining(at: now) <= 0, reflectedBlock != blockKey(running), reflectionPresentation == nil {
            reflectedBlock = blockKey(running)
            if runsSystemEffects, UserDefaults.standard.object(forKey: "chime") as? Bool ?? true { NSSound(named: "Glass")?.play() }
            showReflection(.live(ReflectionPrompt(session: running, openedAt: now), task: runningTask))
        }
    }

    @discardableResult
    private func checkDayClose(at date: Date) -> Bool {
        nextCloseCheck = date.addingTimeInterval(60)
        refreshRecovery()
        guard !recovery.needsRetry else { return false }
        do {
            let closes = try store.closeEligibleDays(now: date, after: closeCursor)
            closeCursor = closes.nextAfter
            return closes.attempts.contains { if case .closed = $0.result { true } else { false } }
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    /// Another process, or this one, posted ChangeSignal. The signal carries no payload, so the data revision says
    /// whether there is anything new: an action's own write was already loaded by `perform`'s reload.
    func changeSignalReceived() {
        if let current = try? store.dataRevision(), current == revision { return }
        reload()
    }

    func reload(checkClose: Bool = true) {
        reloadCount += 1
        let selectedBefore = selectedTask?.id
        defer { if selectedTask?.id != selectedBefore { dialOverride = nil } }
        now = clock().date
        refreshRecovery()
        do {
            if checkClose { checkDayClose(at: now) }
            // Writes this reload makes come first; the revision is read before the data, so a write that lands
            // part-way through brings one more reload rather than being missed.
            try store.settleExpiredPause(now: now)
            let loaded = try store.dataRevision()
            let before = snapshot.running
            snapshot = try store.snapshot(for: DayKey(now), now: now)
            pauseDeadline = snapshot.running?.pauseExpiry
            if let before, let running, before.id == running.id,
               before.recoveryTrimSeconds != running.recoveryTrimSeconds {
                invalidateRecovery([running.id])
            }
            inbox = try store.inbox()
            carryover = try store.carryover(before: snapshot.day)
            upcoming = try store.upcoming(now: now)
            logbook = try store.logbook()
            liveTags = try store.tags()
            deferredReflections = try store.deferredReflections()
            dayCloses = try store.recentDayCloses()
            revision = loaded
            if let id = selectedTaskId, !snapshot.tasks.contains(where: { $0.id == id && $0.task.status.isOpen }) {
                selectedTaskId = nil
            }
            reconcile()
            reconcileReflection()
        } catch {
            self.error = error.localizedDescription
        }
        refreshBlocking()
        planning.refresh()
        if runsSystemEffects { planning.check(now: now) }
    }

    @discardableResult
    private func refreshRecovery() -> Bool {
        let before = recovery.status?.unresolvedSessionIDs ?? []
        let unavailable = recovery.needsRetry
        recovery.refresh()
        let after = recovery.status?.unresolvedSessionIDs ?? []
        guard before != after || unavailable != recovery.needsRetry else { return false }
        var affected = before.union(after)
        if recovery.needsRetry, let running, running.kind == .focus { affected.insert(running.id) }
        invalidateRecovery(affected)
        return true
    }

    /// Browser heartbeats are written silently, so connections are re-read this often even when nothing else changes.
    private static let blockingRecheck: TimeInterval = 15

    private var blockingRefreshDue: Date {
        min(blocking.policy.nextChange ?? .distantFuture, blocking.now.addingTimeInterval(Self.blockingRecheck))
    }

    /// Re-reads the blocker and applies it: hides apps now in force and closes an overlay whose rule no longer is.
    func refreshBlocking() {
        NSTimeZone.resetSystemTimeZone()
        let at = clock().date
        do {
            blocking = BlockingState(status: try store.blockStatus(now: at, calendar: .current), now: at,
                                     failedAppRuleIDs: appBlocker.failedRuleIDs)
        } catch {
            self.error = error.localizedDescription
            return
        }
        if runsSystemEffects {
            appBlocker.enforce(blocking)
            blockOverlay.reconcile(with: blocking)
        }
    }

    func updateAppBlockingFailures(_ ids: Set<String>) {
        blocking.failedAppRuleIDs = ids
    }

    /// Keeps the one pending notification in step with the running session, whoever changed it.
    private func reconcile() {
        if !sweptStaleTimers {
            // A request left by a session that ended while Three was closed (`three stop`, an expired pause) would
            // still fire as "Time's up". Once per launch, drop every timer request that isn't the running session's.
            sweptStaleTimers = true
            notifications.pendingTimerIDs { [weak self] ids in
                Task { @MainActor in self?.removeStaleTimers(ids) }
            }
        }
        guard let running, !running.isPaused, !recovery.suspendsReconciliation(for: running), running.remaining(at: now) > 0 else {
            var stale: [String] = []
            if let scheduled = scheduledNotification {
                stale.append(scheduled.id)
                scheduledNotification = nil
                notificationRevision += 1
            }
            // A request from before launch, such as one left by a pause made while Three was closed, would still
            // fire. Remove the session's own request once, not on every tick.
            if let running, withdrawnSessionID != running.id, !stale.contains(running.id) { stale.append(running.id) }
            if !stale.isEmpty { notifications.removePending(stale) }
            withdrawnSessionID = running?.id
            return
        }
        withdrawnSessionID = nil
        if let s = scheduledNotification, s.id == running.id, s.end == running.plannedEnd { return }
        let content = UNMutableNotificationContent()
        content.userInfo = TimerNotificationIdentity(session: running).userInfo
        if running.kind == .focus {
            content.categoryIdentifier = TimerNotificationRoute.focusCategory
            content.title = "Time's up: \(runningTask?.task.title ?? "focus block")"
            content.body = "How did it go?"
        } else {
            content.categoryIdentifier = TimerNotificationRoute.breakCategory
            content.title = "Break's over"
            content.body = snapshot.nextTask.map { "Next: \($0.task.title) (\($0.task.blockMinutes)m)" } ?? "Nice work today."
        }
        content.sound = .default
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, running.plannedEnd.timeIntervalSince(now)), repeats: false)
        if let old = scheduledNotification { notifications.removePending([old.id]) }
        let id = running.id, end = running.plannedEnd
        notificationRevision += 1
        let revision = notificationRevision
        scheduledNotification = (running.id, running.plannedEnd)
        notifications.add(UNNotificationRequest(identifier: id, content: content, trigger: trigger)) { [weak self] message in
            Task { @MainActor in
                guard let self, self.scheduledNotification?.id == id,
                      self.scheduledNotification?.end == end, self.notificationRevision == revision else { return }
                self.notificationError = message.map { "Timer reminder could not be scheduled. \($0)" }
            }
        }
    }

    /// Decided when the pending list arrives, not at launch: the running session's own request stays.
    private func removeStaleTimers(_ ids: [String]) {
        let keep = Set([running?.id, scheduledNotification?.id].compactMap { $0 })
        let stale = ids.filter { !keep.contains($0) }
        if !stale.isEmpty { notifications.removePending(stale) }
    }

    func retryTimerNotification() {
        if let old = scheduledNotification {
            notifications.removePending([old.id])
        }
        notificationRevision += 1
        scheduledNotification = nil
        notificationError = nil
        reload()
    }

    func handleTimerNotification(action: String, identity: TimerNotificationIdentity?) {
        reload()
        switch TimerNotificationRoute.resolve(action: action, identity: identity, current: running,
                                             saved: deferredReflections, now: now,
                                             recoverySuspended: identity.map {
                                                 $0.kind == .focus && recovery.suspendsReconciliation(for: $0.sessionID)
                                             } ?? recovery.needsRetry) {
        case .liveReflection: finishEarly()
        case .savedReflection(let id):
            if let saved = deferredReflections.first(where: { $0.id == id }) { reviewReflection(saved) }
        case .extendTimer(let expected):
            perform { try store.extend(minutes: 5, expectedSession: expected) }
        case .openMain:
            if hasRecoveryNotice { reviewRecovery() }
        case .stale:
            notificationError = "This reminder no longer matches the timer. Your current timer was left unchanged."
        }
    }

    func shouldPresentTimerNotification(_ identity: TimerNotificationIdentity?) -> Bool {
        reload()
        guard let identity else { return true }
        if identity.kind == .break {
            return running.map(identity.matches) == true || snapshot.sessions.contains {
                identity.matches($0) && $0.remaining(at: now) <= 0
            }
        }
        guard !recovery.suspendsReconciliation(for: identity.sessionID) else { return false }
        // Only a block that has ended, not a paused one. The trigger fires at or after the planned end.
        return running.map { identity.matches($0) && !$0.isPaused && $0.remaining(at: now) <= 0 } == true
            || deferredReflections.contains { identity.matches($0.session) }
    }

    // MARK: Actions

    @discardableResult
    func perform(_ action: () throws -> Void) -> Bool {
        let succeeded: Bool
        do {
            try action()
            error = nil
            succeeded = true
        } catch {
            self.error = error.localizedDescription
            succeeded = false
        }
        reload()
        return succeeded
    }

    func start(_ task: TaskRow? = nil) {
        guard !isTodayClosed else { reviewingDay = snapshot.day; return }
        let target = task ?? selectedTask
        // The dial shows the selected task's length; any other task works out its own.
        let minutes = target?.id == selectedTask?.id ? dialMinutes : nil
        perform { try store.startFocus(taskId: target?.id, minutes: minutes) }
        selectedTaskId = nil
        dialOverride = nil
    }

    func togglePause(expectedSession: Session? = nil) {
        guard let session = expectedSession ?? running else { return start() }
        perform {
            if session.isPaused { try store.resume(expectedSessionID: session.id) }
            else { try store.pause(expectedSessionID: session.id) }
        }
    }

    func extend(_ minutes: Int) { perform { try store.extend(minutes: minutes) } }

    func stop() { perform { try store.stop() } }

    func finishEarly() {
        recovery.refresh()
        if recovery.suspendsReconciliation(for: running) { reviewRecovery(); return }
        if reflectionPresentation != nil {
            if runsSystemEffects { reflection.activate() }
            return
        }
        guard let running, running.kind == .focus else { return }
        reflectedBlock = blockKey(running)
        showReflection(.live(ReflectionPrompt(session: running, openedAt: clock().date), task: runningTask), takeFocus: true)
    }

    /// The break the reflection's Start break button would take now. It reads the database, so callers cache it.
    func suggestedBreakMinutes() -> Int {
        (try? store.suggestedBreakMinutes(now: clock().date)) ?? snapshot.preferences.shortBreakMinutes
    }

    private func blockKey(_ s: Session) -> String { "\(s.id)/\(s.plannedSeconds)/\(s.plannedEnd.timeIntervalSince1970)" }

    func reviewReflection(_ saved: DeferredReflection) {
        guard reflectionPresentation == nil else { return }
        showReflection(.saved(saved))
    }

    func reflectionActivity(note: String) {
        guard case .live(let prompt, let task) = reflectionPresentation?.content else { return }
        reflectionNote = note
        reflectionPresentation?.content = .live(ReflectionPrompt(session: prompt.session, openedAt: clock().date), task: task)
    }

    func dismissReflection(_ saved: DeferredReflection) {
        if perform({ try store.dismissDeferredReflection(saved.id) }), reflectionPresentation?.session.id == saved.id {
            hideReflection()
        }
    }

    func closeReflection() {
        if case .saved(let saved) = reflectionPresentation?.content {
            dismissReflection(saved)
        } else {
            // Closing a prompt opened before the planned end keeps the timer as it is, so the end still prompts.
            if let running, running.remaining(at: clock().date) > 0 { reflectedBlock = nil }
            hideReflection()
        }
    }

    func hideReflection() {
        reflectionPresentation = nil
        suspendedReflectionID = nil
        if runsSystemEffects { reflection.hide() }
    }

    private func showReflection(_ presentation: ReflectionPresentation, takeFocus: Bool = false) {
        reflectionPresentation = presentation
        reflectionNote = presentation.session.note ?? ""
        if runsSystemEffects { reflection.show(presentation, takeFocus: takeFocus || presentation.isSaved) }
    }

    private func reconcileReflection() {
        if case .live(let prompt, _) = reflectionPresentation?.content, let running {
            var expected = prompt.session
            expected.recoveryTrimSeconds = running.recoveryTrimSeconds
            let sameBlock = ReflectionPrompt(session: expected, openedAt: prompt.openedAt).matches(running)
            if sameBlock {
                if recovery.suspendsReconciliation(for: running) {
                    suspendedReflectionID = running.id
                    if prompt.session.recoveryTrimSeconds != running.recoveryTrimSeconds {
                        reflectionPresentation?.content = .live(ReflectionPrompt(session: running, openedAt: prompt.openedAt), task: runningTask)
                    }
                } else if suspendedReflectionID == running.id || prompt.session.recoveryTrimSeconds != running.recoveryTrimSeconds {
                    reflectionPresentation?.content = .live(ReflectionPrompt(session: running, openedAt: now), task: runningTask)
                    suspendedReflectionID = nil
                    reflectedBlock = blockKey(running)
                }
            }
        }
        switch reflectionPresentation?.content {
        case .live(let prompt, _) where !prompt.matches(running):
            hideReflection()
            if running?.isPaused == true { reflectedBlock = nil }
        case .saved(let saved):
            if let current = deferredReflections.first(where: { $0.id == saved.id }) {
                if current.session != saved.session { reflectionPresentation?.content = .saved(current) }
            } else {
                hideReflection()
            }
        default:
            break
        }
    }

    /// Opens the panel where a person asks for one rule for five minutes. Only ever from Three's own UI. The menu that
    /// offered the rule may have been drawn before blocking ended, the rule opened or a broader rule arrived.
    func requestUnblock(_ rule: BlockRule) {
        refreshBlocking()
        guard let rule = blocking.availableRule(id: rule.id) else { return }
        blockOverlay.present(.init(rule: rule, appName: rule.bundleID == nil ? nil : rule.name), mode: .unblock)
    }

    func select(_ row: TaskRow) {
        selectedTaskId = row.id
        dialOverride = nil
    }

    /// Puts the cursor in quick add on `preferred`, or in the Inbox when that list can't take another task.
    /// Switching lists leaves the claim to the field that appears, so the outgoing list's field can't take it.
    func requestQuickAdd(on preferred: Destination? = nil) {
        let shown = destination
        if let preferred { destination = preferred }
        if ![.today, .inbox, .upcoming].contains(destination)
            || (destination == .today && (isTodayClosed || snapshot.activeTaskCount >= Rules.maxTasks)) {
            destination = .inbox
        }
        quickAddPending = true
        if destination == shown { quickAddRequest += 1 }
    }

    func canMoveTodayTask(_ id: String, by offset: Int) -> Bool {
        guard !isTodayClosed else { return false }
        guard let index = todayRows.firstIndex(where: { $0.id == id }) else { return false }
        return todayRows.indices.contains(index + offset)
    }

    func moveTodayTask(_ id: String, by offset: Int) {
        guard canMoveTodayTask(id, by: offset), let index = todayRows.firstIndex(where: { $0.id == id }) else { return }
        perform { try store.moveTask(id, to: index + offset) }
    }

    /// A dropped card: reads the order fresh, so a reload during the drag can't shift where it lands.
    func moveTodayTask(_ id: String, toGap gap: Int) {
        guard let index = TodayOrder.destination(of: id, gap: gap, in: todayRows.map(\.id)) else { return }
        perform { try store.moveTask(id, to: index) }
    }

    func toggleExpanded(_ row: TaskRow) {
        expandedTaskId = expandedTaskId == row.id ? nil : row.id
    }

    /// The day a task is planned for, or nil for the inbox.
    func day(of id: String) -> DayKey? {
        if snapshot.tasks.contains(where: { $0.id == id }) { return snapshot.day }
        return upcoming.first { $0.tasks.contains { $0.id == id } }?.day
    }

    func schedule(_ row: TaskRow, on day: DayKey?) {
        perform {
            if let day, carryover.contains(where: { $0.id == row.id }) {
                _ = try store.carryTask(row.id, to: day)
            } else {
                try store.schedule(row.id, on: day)
            }
        }
    }

    var liveCategories: [ThreeCore.Category] { snapshot.categories.filter { !$0.archived } }

    /// Quick add: `#category`, a duration and a day word override the defaults. Returns whether a task was added.
    @discardableResult
    func capture(_ text: String, defaultDay: DayKey?, categoryID: String? = nil) -> Bool {
        guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        let quick = QuickAdd.parse(text, categories: liveCategories.map(\.name), today: snapshot.day)
        guard !quick.title.isEmpty else {
            error = "Give the task a title, then add #category, a length or a day after it."
            return false
        }
        guard let fallback = liveCategories.first else { return false }
        let new = NewTask(title: quick.title, category: categoryID ?? quick.category ?? fallback.name,
                          blockMinutes: quick.minutes ?? snapshot.preferences.defaultBlockMinutes, tags: quick.tags)
        let day: DayKey? = switch quick.when {
        case .day(let d)?: d
        case .inbox?: nil
        case nil: defaultDay
        }
        perform {
            if let day { try store.addTask(new, day: day, source: .app) } else { try store.addToInbox(new, source: .app) }
        }
        return error == nil
    }
}

@MainActor @Observable
final class ReflectionPresentation {
    enum Content {
        case live(ReflectionPrompt, task: TaskRow?)
        case saved(DeferredReflection)
    }

    var content: Content

    private init(_ content: Content) { self.content = content }

    static func live(_ prompt: ReflectionPrompt, task: TaskRow?) -> ReflectionPresentation {
        ReflectionPresentation(.live(prompt, task: task))
    }

    static func saved(_ reflection: DeferredReflection) -> ReflectionPresentation {
        ReflectionPresentation(.saved(reflection))
    }

    var session: Session {
        switch content {
        case .live(let prompt, _): prompt.session
        case .saved(let saved): saved.session
        }
    }

    var task: TaskRow? {
        switch content {
        case .live(_, let task): task
        case .saved(let saved): saved.task
        }
    }

    var isSaved: Bool {
        if case .saved = content { return true }
        return false
    }
}

/// What the tasks pane shows. History and Trends live in the Review sheet, not here.
enum Destination: String, Hashable, CaseIterable {
    case today, inbox, upcoming, done, tags

    var title: String { rawValue.capitalized }

    /// The order of the capsules and the Go menu (⌘1 to ⌘5).
    static let ordered: [Destination] = [.today, .upcoming, .inbox, .done, .tags]
}

/// The sections of the Review sheet, in order (⌘6 to ⌘8 in the Go menu).
enum ReviewSection: String, Hashable, CaseIterable, Identifiable {
    case day, history, trends

    var id: Self { self }
    var title: String {
        switch self {
        case .day: "Day"
        case .history: "History"
        case .trends: "Trends"
        }
    }
}
