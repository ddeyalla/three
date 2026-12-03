import Foundation
import CryptoKit
import GRDB
import notify

/// Cross-process "the database changed" ping. GRDB observation only sees writes from
/// its own process, so every write posts this and the app reloads on receipt.
public enum ChangeSignal {
    static func name(for databasePath: String) -> String {
        let path = URL(fileURLWithPath: databasePath).standardizedFileURL.resolvingSymlinksInPath().path
        let standard = Store.standardURL.standardizedFileURL.resolvingSymlinksInPath().path
        // Installed older helpers use this name for the standard database.
        if path == standard { return "com.deyalla.three.changed" }
        let digest = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
        return "com.deyalla.three.changed.\(digest)"
    }

    public static func post(databasePath: String = Store.defaultURL.path) {
        notify_post(name(for: databasePath))
    }

    /// Calls `handler` on the main queue after any process writes. Keep the token alive.
    public static func observe(databasePath: String = Store.defaultURL.path, _ handler: @escaping () -> Void) -> Int32 {
        var token: Int32 = 0
        notify_register_dispatch(name(for: databasePath), &token, .main) { _ in handler() }
        return token
    }
}

public struct TaskRow: Hashable, Identifiable, Sendable {
    public var task: FocusTask
    public var category: Category
    public var focusedSeconds: TimeInterval
    public var steps: [Step] = []
    public var tags: [Tag] = []
    public var id: String { task.id }
    public var blockSeconds: TimeInterval { TimeInterval(task.blockMinutes * 60) }
    public var progress: Double { min(1, focusedSeconds / max(1, blockSeconds)) }
}

/// Everything the Today screen, menu bar and `three today` show.
public struct DaySnapshot: Sendable {
    public var day: DayKey
    public var plan: DayPlan?
    public var tasks: [TaskRow]
    public var sessions: [Session]
    public var running: Session?
    public var runningTask: TaskRow?
    public var categories: [Category]
    public var preferences: Preferences
    /// When the snapshot was read; `focusedSeconds` counts the running session up to here.
    public var takenAt: Date

    public var plannedMinutes: Int { tasks.filter { $0.task.status.countsTowardPlan }.reduce(0) { $0 + $1.task.blockMinutes } }
    public var doneCount: Int { tasks.filter { $0.task.status == .done }.count }
    public var activeTaskCount: Int { tasks.filter { $0.task.status.countsTowardPlan }.count }
    public var nextTask: TaskRow? { tasks.first { $0.task.status.isOpen && $0.id != running?.taskId } }

    /// A task's focused time at `now`, counting the running session live.
    public func focusedSeconds(of row: TaskRow, at now: Date) -> TimeInterval {
        guard let running, running.taskId == row.id else { return row.focusedSeconds }
        return row.focusedSeconds + running.elapsed(at: now) - running.elapsed(at: takenAt)
    }

    public func focusSeconds(at now: Date) -> TimeInterval {
        sessions.filter { $0.kind == .focus }.reduce(0) { $0 + $1.elapsed(at: now) }
    }
}

/// Where `Store.carry(_:to:)` puts accepted work.
public enum CarryDestination: Equatable, Sendable {
    /// An explicit later day.
    case day(DayKey)
    /// The day after the task's own plan day, even when that day has passed: MCP `carry_task` without a date,
    /// and the app's "Push to tomorrow".
    case dayAfterPlan
    /// "Tomorrow" from where you stand: work from `today` or an earlier day goes to `today` + 1, never to a day
    /// that has already passed; work planned after today moves to the day after its own. The CLI's `three tomorrow`.
    case tomorrow(today: DayKey)

    /// nil only for `dayAfterPlan` when the task has no plan day.
    func resolved(sourceDay: DayKey?) -> DayKey? {
        switch self {
        case .day(let day): day
        case .dayAfterPlan: sourceDay?.adding(days: 1)
        case .tomorrow(let today): max(sourceDay ?? today, today).adding(days: 1)
        }
    }
}

public struct NewTask: Sendable {
    public var title: String
    public var category: String
    public var blockMinutes: Int
    public var scheduledStart: Date?
    public var strict: Bool
    public var linearRef: String?
    public var notes: String
    /// Tag names; missing tags are created.
    public var tags: [String]

    public init(title: String, category: String, blockMinutes: Int, scheduledStart: Date? = nil,
                strict: Bool = false, linearRef: String? = nil, notes: String = "", tags: [String] = []) {
        self.title = title
        self.category = category
        self.blockMinutes = blockMinutes
        self.scheduledStart = scheduledStart
        self.strict = strict
        self.linearRef = linearRef
        self.notes = notes
        self.tags = tags
    }
}

extension Store {
    /// Every Store write goes through here: one write transaction, then the cross-process change signal.
    @discardableResult
    func write<T>(_ body: (Database) throws -> T) throws -> T {
        try write(signalIf: { _ in true }, body)
    }

    /// A write that signals only when `changed` says its result changed something. Writes that run on a timer
    /// (planning claims and notices, day close) use this, so an idle tick doesn't make the app reload.
    @discardableResult
    func write<T>(signalIf changed: (T) -> Bool, _ body: (Database) throws -> T) throws -> T {
        let result = try db.write(body)
        if changed(result) { ChangeSignal.post(databasePath: db.path) }
        return result
    }

    // MARK: Reads

    /// Settles an expired pause first, so the snapshot never shows a session that has already ended.
    public func snapshot(for day: DayKey = .today, now: Date = Date()) throws -> DaySnapshot {
        try settleExpiredPause(now: now)
        return try db.read { try snapshot(for: day, now: now, $0) }
    }

    /// One day's snapshot inside a read; the caller has already settled an expired pause.
    func snapshot(for day: DayKey, now: Date, _ db: Database) throws -> DaySnapshot {
        let categories = try Category.filter(Column("deletedAt") == nil).order(Column("position")).fetchAll(db)
        let plan = try DayPlan.filter(Column("day") == day && Column("deletedAt") == nil).fetchOne(db)
        let tasks = try plan.map {
            try FocusTask.filter(Column("dayPlanId") == $0.id && Column("deletedAt") == nil)
                .order(Column("position")).fetchAll(db)
        } ?? []
        let start = day.startDate, end = day.adding(days: 1).startDate
        let sessions = try Session.filter(Column("startedAt") >= start && Column("startedAt") < end)
            .order(Column("startedAt")).fetchAll(db)
        let running = try runningSession(db)
        let rows = try self.rows(for: tasks, db, now: now)
        var runningTask = rows.first { $0.id == running?.taskId }
        if runningTask == nil, let taskId = running?.taskId, let t = try FocusTask.fetchOne(db, key: taskId) {
            runningTask = try self.rows(for: [t], db, now: now).first
        }
        return DaySnapshot(day: day, plan: plan, tasks: rows, sessions: sessions, running: running,
                           runningTask: runningTask, categories: categories, preferences: try preferences(db), takenAt: now)
    }

    public func categories() throws -> [Category] {
        try db.read { try Category.filter(Column("deletedAt") == nil).order(Column("position")).fetchAll($0) }
    }

    // MARK: Planning

    func category(_ nameOrId: String, _ db: Database) throws -> Category {
        let all = try Category.filter(Column("deletedAt") == nil).fetchAll(db)
        if let c = all.first(where: { $0.id == nameOrId || $0.name.caseInsensitiveCompare(nameOrId) == .orderedSame }) {
            return c
        }
        throw ThreeError.noSuchCategory(nameOrId)
    }

    /// The day's live plan, created as a draft when there is none. `day` is unique, so a soft-deleted plan
    /// (legacy or hand-edited databases only) is revived in place as a fresh, empty draft: its tasks stay
    /// deleted with it, and its stale commitment goes, so the next commit records this plan's own. A day that
    /// was closed keeps its frozen summary and stays closed.
    func planRow(_ day: DayKey, source: Source, _ db: Database) throws -> DayPlan {
        let existing = try DayPlan.filter(Column("day") == day).fetchOne(db)
        if let existing, existing.deletedAt == nil { return existing }
        let now = Date()
        let p = DayPlan(id: existing?.id ?? UUID().uuidString, day: day, status: .draft, source: source,
                        createdAt: now, committedAt: nil, updatedAt: now, deletedAt: nil)
        guard let deleted = existing?.deletedAt else {
            try p.insert(db)
            return p
        }
        if try String.fetchOne(db, sql: "SELECT planId FROM dayClose WHERE day = ?", arguments: [day]) != nil {
            throw ThreeError.invalid("A closed day cannot be changed.")
        }
        try db.execute(sql: "UPDATE task SET deletedAt = ? WHERE dayPlanId = ? AND deletedAt IS NULL", arguments: [deleted, p.id])
        try db.execute(sql: "DELETE FROM planCommitment WHERE planId = ?", arguments: [p.id])
        try p.update(db)
        return p
    }

    func requireEditable(_ plan: DayPlan) throws {
        guard plan.deletedAt == nil, plan.status != .closed else {
            throw ThreeError.invalid("A closed day cannot be changed.")
        }
    }

    func editableTask(_ id: String, _ db: Database) throws -> FocusTask {
        guard let task = try FocusTask.fetchOne(db, key: id), task.deletedAt == nil else {
            throw ThreeError.noSuchTask(id)
        }
        if let planId = task.dayPlanId, let plan = try DayPlan.fetchOne(db, key: planId) {
            if plan.deletedAt == nil, plan.status == .closed {
                throw ThreeError.invalid("\(plan.day) is closed, so its tasks can't change. To keep working on this one, carry it to an open day and update the copy.")
            }
            try requireEditable(plan)
        }
        return task
    }

    /// How the CLI names a task, in this order: "2" is the second visible task on `today`, "i2" the second
    /// inbox task, and anything else a full id or an id prefix on any day. Short numbers (up to three digits,
    /// optionally after "i") are always positions, so an out-of-range one never falls through to an id prefix.
    /// `requireOpen` refuses done, dropped and carried tasks with a way forward instead of flipping them.
    public func resolveTask(_ ref: String, today: DayKey = .today, requireOpen: Bool = false) throws -> TaskRow {
        let key = ref.trimmingCharacters(in: .whitespaces).lowercased()
        let digits = key.hasPrefix("i") ? key.dropFirst() : Substring(key)
        let row: TaskRow
        if (1...3).contains(digits.count), digits.allSatisfy({ ("0"..."9").contains($0) }), let n = Int(digits) {
            let list = key.hasPrefix("i") ? try inbox() : try snapshot(for: today).tasks.filter { $0.task.status != .dropped }
            guard n >= 1, n <= list.count else { throw ThreeError.noSuchTask(ref) }
            row = list[n - 1]
        } else {
            row = try task(matching: key)
        }
        if requireOpen, !row.task.status.isOpen { throw try notOpen(row) }
        return row
    }

    /// A live task on any day, or in the inbox, by its full id or an id prefix (case-insensitive).
    /// A prefix shared by two or more live tasks is refused, wherever those tasks are.
    public func task(matching ref: String) throws -> TaskRow {
        let id = ref.trimmingCharacters(in: .whitespaces).uppercased()
        guard !id.isEmpty else { throw ThreeError.noSuchTask(ref) }
        let pattern = id.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_") + "%"
        return try db.read { db in
            // Ids are stored uppercase, so the primary key finds a full id; upper(id) covers any that aren't.
            if let exact = try FocusTask.fetchOne(db, sql: "SELECT * FROM task WHERE deletedAt IS NULL AND id = ?", arguments: [id])
                ?? FocusTask.fetchOne(db, sql: "SELECT * FROM task WHERE deletedAt IS NULL AND upper(id) = ?", arguments: [id]) {
                return try rows(for: [exact], db)[0]
            }
            let matches = try FocusTask.fetchAll(db, sql: "SELECT * FROM task WHERE deletedAt IS NULL AND upper(id) LIKE ? ESCAPE '\\' LIMIT 2",
                                                 arguments: [pattern])
            guard !matches.isEmpty else { throw ThreeError.noSuchTask(ref) }
            guard matches.count == 1 else {
                throw ThreeError.invalid("\"\(ref)\" matches more than one task. Use more of the id.")
            }
            return try rows(for: matches, db)[0]
        }
    }

    private func notOpen(_ row: TaskRow) throws -> ThreeError {
        let title = row.task.title
        switch row.task.status {
        case .dropped:
            return .invalid("\"\(title)\" was dropped. Schedule it on a day to reopen it first.")
        case .carried:
            if let decision = try carryDecision(for: row.id), let copy = decision.copyTaskId, let day = decision.destinationDay {
                return .invalid("\"\(title)\" moved to \(day). Use its copy there: \(copy).")
            }
            return .invalid("\"\(title)\" already moved to another day.")
        default:
            return .invalid("\"\(title)\" is already \(row.task.status.rawValue).")
        }
    }

    func liveTasks(_ planId: String?, _ db: Database) throws -> [FocusTask] {
        try FocusTask.filter(Column("dayPlanId") == planId && Column("deletedAt") == nil)
            .order(Column("position")).fetchAll(db)
    }

    /// Inserts into `plan`, or into the inbox when `plan` is nil. Only a day counts toward the five-task cap.
    func insertTask(_ new: NewTask, plan: DayPlan?, source: Source, _ db: Database) throws -> FocusTask {
        if let plan { try requireEditable(plan) }
        let title = new.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { throw ThreeError.invalid("A task needs a title.") }
        guard (5...480).contains(new.blockMinutes) else { throw ThreeError.invalid("Blocks are 5 to 480 minutes.") }
        let existing = try liveTasks(plan?.id, db)
        if plan != nil { try checkCap(existing) }
        let t = FocusTask(id: UUID().uuidString, dayPlanId: plan?.id, position: (existing.map(\.position).max() ?? -1) + 1,
                          title: title, categoryId: try category(new.category, db).id, blockMinutes: new.blockMinutes,
                          scheduledStart: new.scheduledStart, strict: new.strict, status: .todo,
                          linearRef: new.linearRef, notes: new.notes, createdBy: source, updatedAt: Date(), deletedAt: nil)
        try t.insert(db)
        try link(t.id, to: new.tags, db)
        return t
    }

    func checkCap(_ dayTasks: [FocusTask]) throws {
        guard dayTasks.filter(\.status.countsTowardPlan).count < Rules.maxTasks else {
            throw ThreeError.tooManyTasks
        }
    }

    @discardableResult
    public func addTask(_ new: NewTask, day: DayKey = .today, source: Source) throws -> FocusTask {
        try write { db in try insertTask(new, plan: planRow(day, source: source, db), source: source, db) }
    }

    /// Replaces the day's untouched tasks with `tasks`. Untouched means still to do, never focused on and not
    /// carried in. Everything else stays: worked, done, partial and dropped tasks, and accepted carry-over copies,
    /// whose sources are already marked carried and can't be carried again.
    public func setPlan(_ tasks: [NewTask], day: DayKey, source: Source, commit: Bool) throws {
        try write { db in
            var plan = try planRow(day, source: source, db)
            try requireEditable(plan)
            guard commit || plan.status == .draft else {
                throw ThreeError.invalid("A draft cannot replace a committed plan. Replan explicitly with commit=true.")
            }
            let live = try liveTasks(plan.id, db)
            let candidates = live.filter { $0.status == .todo && $0.carriedFromTaskId == nil }.map(\.id)
            let worked = candidates.isEmpty ? [] : Set(try String.fetchAll(db, sql: """
                SELECT DISTINCT taskId FROM session WHERE taskId IN (\(databaseQuestionMarks(count: candidates.count)))
                """, arguments: StatementArguments(candidates)))
            var kept = 0
            for var t in live {
                guard t.status == .todo && !worked.contains(t.id) && t.carriedFromTaskId == nil else {
                    if t.status.countsTowardPlan { kept += 1 }
                    continue
                }
                t.deletedAt = Date(); t.updatedAt = Date()
                try t.update(db)
            }
            for new in tasks {
                // Same check, same moment as before; only the message says the kept work is what fills the day.
                do { _ = try insertTask(new, plan: plan, source: source, db) }
                catch ThreeError.tooManyTasks where kept > 0 { throw ThreeError.replanFull(kept: kept) }
            }
            plan.source = source
            if commit {
                try commitPlan(&plan, at: Date(), db)
            } else {
                plan.updatedAt = Date()
                try plan.update(db)
            }
        }
    }

    public func commit(day: DayKey = .today) throws {
        try write { db in
            guard var plan = try DayPlan.filter(Column("day") == day && Column("deletedAt") == nil).fetchOne(db) else {
                throw ThreeError.invalid("No plan for \(day).")
            }
            try requireEditable(plan)
            try commitPlan(&plan, at: Date(), db)
        }
    }

    /// The one "commit a plan" transition: freeze the commitment snapshot (drafts only), mark the plan committed and
    /// stamp when. An existing `committedAt` (a legacy date merge can leave one on a draft) is kept, unless
    /// `restamp` is set: starting focus on a draft has always stamped the moment work began.
    func commitPlan(_ plan: inout DayPlan, at now: Date, restamp: Bool = false, _ db: Database) throws {
        try captureCommitment(plan, at: now, db)
        plan.status = .committed
        plan.committedAt = restamp ? now : plan.committedAt ?? now
        plan.updatedAt = now
        try plan.update(db)
    }

    /// `sessionNote` lands on the task's running focus block when this status change ends it.
    public func updateTask(_ id: String, title: String? = nil, category: String? = nil,
                           blockMinutes: Int? = nil, status: TaskStatus? = nil, notes: String? = nil,
                           sessionNote: String? = nil) throws {
        try write { db in
            var t = try editableTask(id, db)
            if let title {
                let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !clean.isEmpty else { throw ThreeError.invalid("A task needs a title.") }
                t.title = clean
            }
            if let category { t.categoryId = try self.category(category, db).id }
            if let blockMinutes {
                guard (5...480).contains(blockMinutes) else { throw ThreeError.invalid("Blocks are 5 to 480 minutes.") }
                t.blockMinutes = blockMinutes
            }
            if let status {
                guard t.status != .carried else {
                    throw ThreeError.invalid("That task already moved to another day.")
                }
                // Carried means an accepted copy exists on a later day; only carrying creates one.
                guard status != .carried else {
                    throw ThreeError.invalid("Carry the task to a later day instead of setting it to carried.")
                }
                if status == .active, try runningSession(db, settlingAt: Date())?.taskId != id {
                    throw ThreeError.invalid("Start focus to activate a task.")
                }
                if let planId = t.dayPlanId, !t.status.countsTowardPlan, status.countsTowardPlan {
                    try checkCap(liveTasks(planId, db))
                }
                t.status = status
                if status.isOpen { try clearDismissal(id, db) }
            }
            if let notes { t.notes = notes }
            t.updatedAt = Date()
            try t.update(db)
            if let status { try setDone(id, status == .done, at: t.updatedAt, db) }
            // A closed task can't keep a timer running: done ends its block as done, otherwise as stopped.
            if let status, !status.isOpen, var s = try runningSession(db, settlingAt: Date()), s.taskId == id {
                if status == .done { s.outcome = .done }
                if let sessionNote, !sessionNote.isEmpty { s.note = sessionNote }
                try end(&s, reason: status == .done ? .completed : .stopped, at: Date(), db)
            }
        }
    }

    /// Moves a task to `index` among the day's visible tasks. Dropped tasks are hidden, so they sink to the end.
    public func moveTask(_ id: String, to index: Int) throws {
        try write { db in
            let moving = try editableTask(id, db)
            let others = try liveTasks(moving.dayPlanId, db).filter { $0.id != id }
            var tasks = others.filter { $0.status != .dropped }
            tasks.insert(moving, at: max(0, min(index, tasks.count)))
            tasks += others.filter { $0.status == .dropped }
            for (i, var t) in tasks.enumerated() where t.position != i {
                t.position = i; t.updatedAt = Date()
                try t.update(db)
            }
        }
    }

    public func removeTask(_ id: String) throws {
        try write { db in
            var t = try editableTask(id, db)
            guard t.status != .carried else {
                throw ThreeError.invalid("That task already moved to another day.")
            }
            let worked = try Session.filter(Column("taskId") == id).fetchCount(db) > 0
            if var s = try runningSession(db, settlingAt: Date()), s.taskId == id { try end(&s, reason: .stopped, at: Date(), db) }
            if worked { t.status = .dropped } else { t.deletedAt = Date() }
            t.updatedAt = Date()
            try t.update(db)
        }
    }

    // MARK: Timer

    /// The running timer, if any. Every "what is running" read goes through here, so the rule for which session
    /// counts as running lives in one place. A read sees the database as the last settle left it: public read
    /// entry points call `settleExpiredPause(now:)` first, so a pause past its limit has already ended.
    func runningSession(_ db: Database) throws -> Session? {
        try Session.filter(Column("endedAt") == nil).fetchOne(db)
    }

    /// The running timer, for a write: a pause past its limit at `now` is ended first, in the same transaction,
    /// so no write ever extends, resumes or blocks on a session that has already ended.
    func runningSession(_ db: Database, settlingAt now: Date) throws -> Session? {
        try settleExpiredPause(db, now: now)
        return try runningSession(db)
    }

    /// Ends a pause past its limit the way `stop` ends a session: stopped, no reflection, an active task left
    /// partial. It takes effect at the limit, not when someone notices, with the paused time counted up to then.
    /// The change is signalled on commit even when the surrounding write would not signal, such as an idle day close.
    @discardableResult
    func settleExpiredPause(_ db: Database, now: Date) throws -> Bool {
        guard var s = try runningSession(db), let pausedAt = s.pausedAt, s.pauseHasExpired(at: now) else { return false }
        let limit = pausedAt.addingTimeInterval(Session.pauseLimit)
        // Recovery is tracked at the moment of noticing, which is never before a gap's last observation. The pause
        // is whole minutes, so no rounding credit applies.
        try trackRecoverySession(s, at: now, db)
        s.pausedSeconds += Int(Session.pauseLimit)
        s.pausedAt = nil
        s.endedAt = limit
        s.endReason = .stopped
        s.updatedAt = limit
        try s.update(db)
        try leaveTaskPartial(s, at: limit, db)
        let path = self.db.path
        db.afterNextTransaction(onCommit: { _ in ChangeSignal.post(databasePath: path) })
        return true
    }

    /// Persists the end of a pause past its limit, if there is one. Reads first, so it opens no write transaction
    /// when nothing has expired. Every public read that reports the timer calls this, so the CLI, MCP, the browser
    /// host, day close and the app all see the same ended session whether or not the app is open.
    @discardableResult
    public func settleExpiredPause(now: Date = Date()) throws -> Bool {
        let due = try db.read { try runningSession($0)?.pauseHasExpired(at: now) ?? false }
        guard due else { return false }
        return try db.write { try settleExpiredPause($0, now: now) }
    }

    /// `settleExpiredPause(now:)` for async readers, off the caller's thread.
    func settleExpiredPauseInBackground(now: Date) async throws {
        let due = try await db.read { try self.runningSession($0)?.pauseHasExpired(at: now) ?? false }
        if due { _ = try await db.write { try self.settleExpiredPause($0, now: now) } }
    }

    /// What `stop` does to the task: a block stopped while its task was active leaves it partial.
    private func leaveTaskPartial(_ s: Session, at now: Date, _ db: Database) throws {
        if let taskId = s.taskId, var t = try FocusTask.fetchOne(db, key: taskId), t.status == .active {
            t.status = .partial; t.updatedAt = now
            try t.update(db)
        }
    }

    private func end(_ s: inout Session, reason: EndReason, at now: Date, _ db: Database) throws {
        try trackRecoverySession(s, at: now, finishingPause: true, db)
        if let pausedAt = s.pausedAt {
            s.pausedSeconds += max(0, Int(now.timeIntervalSince(pausedAt)))
            s.pausedAt = nil
        }
        s.endedAt = now
        s.endReason = reason
        s.updatedAt = now
        try s.update(db)
    }

    /// Starts a focus session on `taskId`, or on the next open task of today.
    /// A running break is ended first; a running focus session is an error.
    @discardableResult
    public func startFocus(taskId: String? = nil, minutes: Int? = nil, now: Date = Date()) throws -> Session {
        try write { try startFocus(taskId: taskId, minutes: minutes, now: now, $0) }
    }

    @discardableResult
    private func startFocus(taskId: String?, minutes: Int? = nil, now: Date, _ db: Database) throws -> Session {
        if var running = try runningSession(db, settlingAt: now) {
            guard running.kind == .break else { throw ThreeError.alreadyRunning }
            try end(&running, reason: .completed, at: now, db)
        }
        var task: FocusTask
        if let taskId {
            guard let t = try FocusTask.fetchOne(db, key: taskId), t.deletedAt == nil else { throw ThreeError.noSuchTask(taskId) }
            task = t
        } else {
            guard let plan = try DayPlan.filter(Column("day") == DayKey(now)).fetchOne(db),
                  let t = try liveTasks(plan.id, db).first(where: { $0.status.isOpen }) else { throw ThreeError.nothingToStart }
            task = t
        }
        task = try editableTask(task.id, db)
        guard task.status.isOpen else { throw ThreeError.invalid("Reopen the task before starting it.") }
        guard task.dayPlanId != nil else { throw ThreeError.invalid("Plan it for today before starting it.") }
        let focused = try Session.filter(Column("taskId") == task.id && Column("kind") == SessionKind.focus)
            .fetchAll(db).reduce(0) { $0 + $1.elapsed(at: now) }
        let left = Int((TimeInterval(task.blockMinutes * 60) - focused) / 60)
        let session = try preferences(db).sessionMinutes
        let planned = minutes ?? (left >= 5 ? min(left, session) : session)
        guard (1...480).contains(planned) else { throw ThreeError.invalid("Sessions are 1 to 480 minutes.") }
        let s = Session(id: UUID().uuidString, taskId: task.id, kind: .focus, plannedSeconds: planned * 60,
                        startedAt: now, pausedAt: nil, pausedSeconds: 0, endedAt: nil, endReason: nil,
                        outcome: nil, focusRating: nil, note: nil, updatedAt: now)
        try s.insert(db)
        try trackRecoverySession(s, at: now, db)
        task.status = .active
        task.updatedAt = now
        try task.update(db)
        // Starting work on a draft is the commitment.
        if let planId = task.dayPlanId, var plan = try DayPlan.fetchOne(db, key: planId), plan.status == .draft {
            try commitPlan(&plan, at: now, restamp: true, db)
        }
        return s
    }

    /// Same as `carry(id, to: .dayAfterPlan)`. Kept for the app's "Push to tomorrow".
    @discardableResult
    public func pushToTomorrow(_ id: String, now: Date = Date()) throws -> FocusTask {
        try carry(id, to: .dayAfterPlan, now: now)
    }

    /// Same as `carry(id, to: .day(day))`. Kept for the app's Accept.
    @discardableResult
    public func carryTask(_ id: String, to day: DayKey, now: Date = Date()) throws -> FocusTask {
        try carry(id, to: .day(day), now: now)
    }

    /// Accepts unfinished work onto a later day without moving its focus history: the source becomes
    /// `carried` and a copy with its steps and tags joins the destination. Repeating the same carry returns
    /// the same copy. The destination is resolved in the same transaction as the carry.
    @discardableResult
    public func carry(_ id: String, to destination: CarryDestination, now: Date = Date()) throws -> FocusTask {
        try write { db in
            if let decision = try CarryDecision.fetchOne(db, key: id) {
                guard decision.decision == .accepted, let copyId = decision.copyTaskId,
                      let copy = try FocusTask.fetchOne(db, key: copyId) else {
                    throw ThreeError.invalid("That work has already been dismissed.")
                }
                // A removed copy isn't a successful carry. Its lineage still holds the source, so refuse.
                guard copy.deletedAt == nil else {
                    let day = decision.destinationDay.map { " on \($0)" } ?? ""
                    throw ThreeError.invalid("That work was carried\(day), but its copy there was removed.")
                }
                // The source's day, even if that plan was deleted since.
                let sourceDay = try DayKey.fetchOne(db, sql: "SELECT day FROM dayPlan JOIN task ON task.dayPlanId = dayPlan.id WHERE task.id = ?", arguments: [id])
                guard let day = destination.resolved(sourceDay: sourceDay) else { throw ThreeError.noSuchTask(id) }
                if decision.destinationDay != day {
                    throw ThreeError.invalid("That work has already been accepted onto another day.")
                }
                return copy
            }
            var (t, plan) = try carrySource(id, now: now, db)
            guard let destination = destination.resolved(sourceDay: plan.day) else { throw ThreeError.noSuchTask(id) }
            guard destination > plan.day else { throw ThreeError.invalid("Carry unfinished work to a later day.") }
            let target = try planRow(destination, source: .app, db)
            try requireEditable(target)
            let existing = try liveTasks(target.id, db)
            try checkCap(existing)
            var copy = t
            copy.id = UUID().uuidString
            copy.dayPlanId = target.id
            copy.position = (existing.map(\.position).max() ?? -1) + 1
            copy.scheduledStart = nil
            copy.status = .todo
            copy.updatedAt = now
            copy.carriedFromTaskId = id
            try copy.insert(db)
            try db.execute(sql: "INSERT INTO taskTag(taskId, tagId) SELECT ?, tagId FROM taskTag WHERE taskId = ?", arguments: [copy.id, id])
            for var step in try Step.filter(Column("taskId") == id).fetchAll(db) {
                step.id = UUID().uuidString
                step.taskId = copy.id
                step.updatedAt = now
                try step.insert(db)
            }
            try CarryDecision(sourceTaskId: id, decision: .accepted, copyTaskId: copy.id,
                              destinationDay: destination, decidedAt: now).insert(db)
            t.status = .carried
            t.updatedAt = now
            try t.update(db)
            return copy
        }
    }

    /// Closes a running break at its planned end, even if the app noticed late.
    public func finishBreakIfDue(now: Date = Date()) throws {
        let due = try db.read { db in try runningSession(db) }.flatMap { s in
            s.kind == .break && !s.isPaused && s.remaining(at: now) <= 0 ? s : nil
        }
        guard due != nil else { return }
        try write { db in
            guard var s = try runningSession(db, settlingAt: now), s.kind == .break, !s.isPaused, s.remaining(at: now) <= 0 else { return }
            try end(&s, reason: .completed, at: min(now, s.plannedEnd), db)
        }
    }

    public func pause(expectedSessionID: String? = nil, now: Date = Date()) throws {
        try write { db in
            guard var s = try runningSession(db, settlingAt: now) else { throw ThreeError.noRunningSession }
            if let expectedSessionID, s.id != expectedSessionID {
                throw ThreeError.invalid("This timer changed. Use the current session's controls.")
            }
            guard s.pausedAt == nil else { return }
            try trackRecoverySession(s, at: now, db)
            s.pausedAt = now; s.updatedAt = now
            try s.update(db)
        }
    }

    public func resume(expectedSessionID: String? = nil, now: Date = Date()) throws {
        try write { db in
            guard var s = try runningSession(db, settlingAt: now) else { throw ThreeError.noRunningSession }
            if let expectedSessionID, s.id != expectedSessionID {
                throw ThreeError.invalid("This timer changed. Use the current session's controls.")
            }
            guard let pausedAt = s.pausedAt else { return }
            try trackRecoverySession(s, at: now, finishingPause: true, db)
            s.pausedSeconds += max(0, Int(now.timeIntervalSince(pausedAt)))
            s.pausedAt = nil; s.updatedAt = now
            try s.update(db)
        }
    }

    public func extend(minutes: Int, expectedSession: Session? = nil, now: Date = Date()) throws {
        guard (1...480).contains(minutes) else { throw ThreeError.invalid("Add 1 to 480 minutes.") }
        try write { db in
            guard var s = try runningSession(db, settlingAt: now) else { throw ThreeError.noRunningSession }
            try trackRecoverySession(s, at: now, db)
            if let expectedSession, !ReflectionPrompt(session: expectedSession, openedAt: now).matches(s) {
                throw ThreeError.invalid("This focus block changed. Open its reflection again.")
            }
            // Extending an overrun block adds time from now, not from the old end.
            let overrun = max(0, -Int(s.remaining(at: now)))
            s.plannedSeconds += overrun + minutes * 60
            s.updatedAt = now
            try s.update(db)
        }
    }

    /// Ends whatever is running without a reflection.
    public func stop(now: Date = Date()) throws {
        try write { db in
            guard var s = try runningSession(db, settlingAt: now) else { throw ThreeError.noRunningSession }
            try end(&s, reason: .stopped, at: now, db)
            try leaveTaskPartial(s, at: now, db)
        }
    }

    /// Ends the running focus session with the reflection answers, then does what `ending` says and records the
    /// break choice it implies. `breakMinutes` is the break a caller showed; nil takes the suggestion at `now`.
    public func finishFocus(outcome: Outcome, rating: FocusRating, note: String?, markTaskDone: Bool,
                            expectedSession: Session? = nil, then ending: FocusEnding = .stop,
                            breakMinutes: Int? = nil, now: Date = Date()) throws {
        try finishFocus(outcome: outcome, rating: rating, note: note, markTaskDone: markTaskDone,
                        expectedSession: expectedSession, ending: .success(ending), breakMinutes: breakMinutes, now: now)
    }

    /// The older shape, kept for the app's reflection panel: a continuation plus an optional break decision that
    /// must agree with it. A disagreeing pair is refused after the running-session checks, before anything is written.
    public func finishFocus(outcome: Outcome, rating: FocusRating, note: String?, markTaskDone: Bool,
                            expectedSession: Session? = nil, continuation: FocusContinuation,
                            breakDecision: BreakDecision? = nil, breakMinutes: Int? = nil, now: Date = Date()) throws {
        try finishFocus(outcome: outcome, rating: rating, note: note, markTaskDone: markTaskDone,
                        expectedSession: expectedSession,
                        ending: Result { try FocusEnding(continuation, breakDecision: breakDecision) },
                        breakMinutes: breakMinutes, now: now)
    }

    private func finishFocus(outcome: Outcome, rating: FocusRating, note: String?, markTaskDone: Bool,
                             expectedSession: Session?, ending: Result<FocusEnding, any Error>, breakMinutes: Int?,
                             now: Date) throws {
        try write { db in
            guard var s = try runningSession(db, settlingAt: now), s.kind == .focus else { throw ThreeError.noRunningSession }
            if let expectedSession, !ReflectionPrompt(session: expectedSession, openedAt: now).matches(s) {
                throw ThreeError.invalid("This focus block changed. Open its reflection again.")
            }
            let ending = try ending.get()
            try finishFocus(&s, outcome: outcome, rating: rating, note: note, markTaskDone: markTaskDone, now: now, db)
            switch ending {
            case .stop, .stopSkippingBreak: break
            case .takeBreak: try startBreak(minutes: breakMinutes, now: now, db)
            case .startTask(let id): try startFocus(taskId: id, now: now, db)
            }
            if let decision = ending.breakDecision {
                try RecordedBreakDecision(sessionId: s.id, decision: decision, decidedAt: now).insert(db)
            }
        }
    }

    func finishFocus(_ session: inout Session, outcome: Outcome, rating: FocusRating, note: String?,
                     markTaskDone: Bool, now: Date, _ db: Database) throws {
        session.outcome = outcome
        session.focusRating = rating
        session.note = note?.isEmpty == true ? nil : note
        try end(&session, reason: .completed, at: now, db)
        if let taskId = session.taskId, var task = try FocusTask.fetchOne(db, key: taskId) {
            task.status = markTaskDone ? .done : .partial
            task.updatedAt = now
            try task.update(db)
            try setDone(taskId, markTaskDone, at: now, db)
        }
    }

    /// Stamps when a task became done, keeping the first stamp if it was already done; clears it otherwise.
    func setDone(_ id: String, _ done: Bool, at now: Date, _ db: Database) throws {
        try db.execute(sql: "UPDATE task SET doneAt = CASE WHEN ? THEN COALESCE(doneAt, ?) ELSE NULL END WHERE id = ?",
                       arguments: [done, now, id])
    }

    public func setTaskStatus(_ id: String, _ status: TaskStatus, sessionNote: String? = nil) throws {
        try updateTask(id, status: status, sessionNote: sessionNote)
    }

    /// 5 minutes normally; 15 once you've focused ~100 minutes since the last long break.
    public func suggestedBreakMinutes(now: Date = Date()) throws -> Int {
        try db.read { try suggestedBreakMinutes(now: now, $0) }
    }

    private func suggestedBreakMinutes(now: Date, _ db: Database) throws -> Int {
        let prefs = try preferences(db)
        let today = try Session.filter(Column("startedAt") >= DayKey(now).startDate).order(Column("startedAt")).fetchAll(db)
        let lastLong = today.last { $0.kind == .break && $0.elapsed(at: now) >= TimeInterval(prefs.longBreakMinutes * 60 - 60) }
        let since = today.filter { $0.kind == .focus && $0.startedAt > (lastLong?.startedAt ?? .distantPast) }
        let focused = since.reduce(0) { $0 + $1.elapsed(at: now) }
        return focused >= TimeInterval(prefs.longBreakAfterMinutes * 60) ? prefs.longBreakMinutes : prefs.shortBreakMinutes
    }

    @discardableResult
    public func startBreak(minutes: Int? = nil, now: Date = Date()) throws -> Session {
        try write { try startBreak(minutes: minutes, now: now, $0) }
    }

    @discardableResult
    private func startBreak(minutes: Int?, now: Date, _ db: Database) throws -> Session {
        let planned = try minutes ?? suggestedBreakMinutes(now: now, db)
        guard (1...120).contains(planned) else { throw ThreeError.invalid("Breaks are 1 to 120 minutes.") }
        if var running = try runningSession(db, settlingAt: now) {
            guard running.kind == .break else { throw ThreeError.alreadyRunning }
            try end(&running, reason: .stopped, at: now, db)
        }
        let s = Session(id: UUID().uuidString, taskId: nil, kind: .break, plannedSeconds: planned * 60,
                        startedAt: now, pausedAt: nil, pausedSeconds: 0, endedAt: nil, endReason: nil,
                        outcome: nil, focusRating: nil, note: nil, updatedAt: now)
        try s.insert(db)
        return s
    }
}
