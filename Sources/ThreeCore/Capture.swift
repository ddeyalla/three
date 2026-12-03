import Foundation
import GRDB

// Inbox, steps, categories and preferences: everything around the day's plan.

extension Store {
    // MARK: Preferences

    func preferences(_ db: Database) throws -> Preferences {
        try stored(Preferences.self, db)
    }

    public func preferences() throws -> Preferences {
        try db.read { try preferences($0) }
    }

    public func setPreferences(_ p: Preferences) throws {
        try save(p)
    }

    /// Reads, changes and saves the timer defaults in one transaction, so a concurrent change to another field
    /// is never overwritten. A change that leaves them as they were writes nothing and signals nothing.
    /// Returns the defaults as they now stand.
    @discardableResult
    public func updatePreferences(_ change: (inout Preferences) throws -> Void) throws -> Preferences {
        try write(signalIf: \.changed) { db in
            let old = try preferences(db)
            var new = old
            try change(&new)
            if new != old { try save(new, db) }
            return (preferences: new, changed: new != old)
        }.preferences
    }

    // MARK: Inbox

    /// Open tasks with no day yet. Open tasks left on earlier days wait in `carryover(before:)` for an
    /// explicit accept or dismiss instead, so each task has exactly one home.
    public func inbox() throws -> [TaskRow] {
        try db.read { db in
            let unplanned = try FocusTask.filter(Column("dayPlanId") == nil && Column("deletedAt") == nil)
                .order(Column("position")).fetchAll(db)
            return try rows(for: unplanned.filter { $0.status.isOpen }, db)
        }
    }

    @discardableResult
    public func addToInbox(_ new: NewTask, source: Source) throws -> FocusTask {
        try write { db in try insertTask(new, plan: nil, source: source, db) }
    }

    /// Quick add, parsed and saved in one transaction against the live categories and timer defaults.
    /// A day word in `text` wins, "inbox" or "someday" means no day, and otherwise the task goes to
    /// `defaultDay` (nil is the inbox). `categoryID` overrides any #category; with neither, the first live
    /// category is used. `today` anchors day words such as "tomorrow".
    @discardableResult
    public func capture(_ text: String, defaultDay: DayKey?, categoryID: String? = nil, source: Source,
                        today: DayKey = .today) throws -> CapturedTask {
        try write { db in
            let live = try Category.filter(Column("archived") == false && Column("deletedAt") == nil)
                .order(Column("position")).fetchAll(db)
            let quick = QuickAdd.parse(text, categories: live.map(\.name), today: today)
            // No live category is unreachable through the app or CLI; the empty name fails as an unknown category.
            let new = try NewTask(title: quick.title, category: categoryID ?? quick.category ?? live.first?.name ?? "",
                              blockMinutes: quick.minutes ?? preferences(db).defaultBlockMinutes, tags: quick.tags)
            let day: DayKey? = switch quick.when {
            case .day(let day)?: day
            case .inbox?: nil
            case nil: defaultDay
            }
            let task = try insertTask(new, plan: day.map { try planRow($0, source: source, db) }, source: source, db)
            return CapturedTask(task: task, day: day)
        }
    }

    /// Plans a task for `day`, or returns it to the inbox when `day` is nil. Planning respects the five-task cap.
    public func schedule(_ id: String, on day: DayKey?) throws {
        try write { db in
            var t = try editableTask(id, db)
            if try runningSession(db, settlingAt: Date())?.taskId == id {
                throw ThreeError.invalid("Finish the running block before moving its task.")
            }
            let plan = try day.map { try planRow($0, source: .app, db) }
            if let plan { try requireEditable(plan) }
            // Scheduling a task where it already is changes nothing, except that it reopens a dropped task.
            let staying = plan?.id == t.dayPlanId
            guard !staying || t.status == .dropped else { return }
            let destination = try liveTasks(plan?.id, db)
            if plan != nil { try checkCap(destination) }
            if !staying {
                t.dayPlanId = plan?.id
                t.position = (destination.map(\.position).max() ?? -1) + 1
            }
            if t.status == .carried { throw ThreeError.invalid("That task already moved to another day.") }
            if t.status == .dropped {
                t.status = .todo
                try clearDismissal(id, db)
            }
            t.updatedAt = Date()
            try t.update(db)
        }
    }

    /// The next `days` days after `from`, each with its planned tasks. Empty days are included.
    public func upcoming(days: Int = 7, from: DayKey = .today, now: Date = Date()) throws -> [DaySnapshot] {
        try settleExpiredPause(now: now)
        return try db.read { db in try (1...days).map { try snapshot(for: from.adding(days: $0), now: now, db) } }
    }

    // MARK: Steps

    func steps(for taskIds: [String], _ db: Database) throws -> [String: [Step]] {
        guard !taskIds.isEmpty else { return [:] }
        return Dictionary(grouping: try Step.filter(taskIds.contains(Column("taskId"))).order(Column("position")).fetchAll(db),
                          by: \.taskId)
    }

    @discardableResult
    public func addStep(to taskId: String, title: String) throws -> Step {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { throw ThreeError.invalid("A step needs a title.") }
        return try write { db in
            _ = try editableTask(taskId, db)
            let last = try Int.fetchOne(db, sql: "SELECT MAX(position) FROM step WHERE taskId = ?", arguments: [taskId]) ?? -1
            let step = Step(id: UUID().uuidString, taskId: taskId, position: last + 1, title: title, done: false, updatedAt: Date())
            try step.insert(db)
            return step
        }
    }

    public func setStep(_ id: String, done: Bool? = nil, title: String? = nil) throws {
        try editStep(id) { step in
            if let done { step.done = done }
            if let title {
                let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !clean.isEmpty else { throw ThreeError.invalid("A step needs a title.") }
                step.title = clean
            }
        }
    }

    /// Flips a step between done and not done, reading its current state in the same transaction.
    public func toggleStep(_ id: String) throws {
        try editStep(id) { $0.done.toggle() }
    }

    private func editStep(_ id: String, _ change: (inout Step) throws -> Void) throws {
        try write { db in
            guard var step = try Step.fetchOne(db, key: id) else { throw ThreeError.invalid("No such step.") }
            _ = try editableTask(step.taskId, db)
            try change(&step)
            step.updatedAt = Date()
            try step.update(db)
        }
    }

    public func removeStep(_ id: String) throws {
        try write { db in
            guard let step = try Step.fetchOne(db, key: id) else { throw ThreeError.invalid("No such step.") }
            _ = try editableTask(step.taskId, db)
            _ = try Step.deleteOne(db, key: id)
        }
    }

    // MARK: Tags

    /// Adds every named tag to one task in one transaction: they all land, or none do. New names become tags.
    public func addTags(_ names: [String], to taskId: String) throws {
        try write { db in
            _ = try editableTask(taskId, db)
            try link(taskId, to: names, db)
        }
    }

    // MARK: Categories

    @discardableResult
    public func addCategory(name: String, colorHex: String) throws -> Category {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw ThreeError.invalid("A category needs a name.") }
        return try write { db in
            let last = try Int.fetchOne(db, sql: "SELECT MAX(position) FROM category") ?? -1
            let c = Category(id: UUID().uuidString, name: name, colorHex: colorHex, position: last + 1,
                             archived: false, updatedAt: Date(), deletedAt: nil)
            try uniqueName(name) { try c.insert(db) }
            return c
        }
    }

    public func updateCategory(_ id: String, name: String? = nil, colorHex: String? = nil, archived: Bool? = nil) throws {
        try write { db in
            guard var c = try Category.fetchOne(db, key: id) else { throw ThreeError.noSuchCategory(id) }
            if let name {
                let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { throw ThreeError.invalid("A category needs a name.") }
                c.name = name
            }
            if let colorHex { c.colorHex = colorHex }
            if let archived {
                if archived, try Category.filter(Column("archived") == false && Column("deletedAt") == nil).fetchCount(db) <= 1 {
                    throw ThreeError.invalid("Keep at least one category.")
                }
                c.archived = archived
            }
            c.updatedAt = Date()
            try uniqueName(c.name) { try c.update(db) }
        }
    }

    private func uniqueName(_ name: String, _ body: () throws -> Void) throws {
        do { try body() } catch let e as DatabaseError where e.resultCode == .SQLITE_CONSTRAINT {
            throw ThreeError.invalid("There's already a category called \(name).")
        }
    }
}

/// What `Store.capture` saved, and the day it went to (nil is the inbox).
public struct CapturedTask: Sendable {
    public let task: FocusTask
    public let day: DayKey?
}

/// Todoist-style quick add: "Write the PRD #writing @launch 45m tomorrow".
/// `#category` matches by prefix, `@tag` names a tag (new ones are created), a duration sets the block,
/// and a day word picks the day ("inbox" or "someday" for none).
/// Durations and days are read from the end of the text only; `#category` and `@tags` from anywhere.
public struct QuickAdd: Equatable, Sendable {
    public enum When: Equatable, Sendable {
        case inbox
        case day(DayKey)
    }

    public var title: String
    public var category: String?
    public var minutes: Int?
    public var when: When?
    public var tags: [String] = []

    public static func parse(_ text: String, categories: [String], today: DayKey = .today) -> QuickAdd {
        var result = QuickAdd(title: "", category: nil, minutes: nil, when: nil)
        var words = text.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        // A duration and a day only count at the end, so "Email Tom about invoice" keeps its words.
        while let last = words.last {
            let lower = last.lowercased()
            if result.category == nil, let match = category(lower, in: categories) {
                result.category = match
            } else if let found = tag(last) {
                result.tags.insert(found, at: 0)
            } else if result.minutes == nil, Int(lower) == nil, last.first?.isNumber == true, let minutes = parseMinutes(lower) {
                // A bare number is part of the title ("Read 3 chapters"); a duration has a unit.
                result.minutes = minutes
            } else if result.when == nil, let when = day(lower, today: today) {
                result.when = when
            } else {
                break
            }
            words.removeLast()
        }
        // A #category is explicit enough to take from anywhere.
        if result.category == nil, let i = words.firstIndex(where: { category($0.lowercased(), in: categories) != nil }) {
            result.category = category(words[i].lowercased(), in: categories)
            words.remove(at: i)
        }
        // @tags are explicit too. An email address doesn't start with "@", so it stays in the title.
        let inline = words.compactMap(tag)
        words.removeAll { tag($0) != nil }
        var seen = Set<String>()
        result.tags = (inline + result.tags).filter { seen.insert($0.lowercased()).inserted }
        result.title = words.joined(separator: " ")
        return result
    }

    /// "@onboarding" → "onboarding". Letters, digits, "-" and "_" only.
    private static func tag(_ token: String) -> String? {
        guard token.hasPrefix("@"), token.count > 1 else { return nil }
        let name = token.dropFirst()
        guard name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else { return nil }
        return String(name)
    }

    private static func category(_ token: String, in categories: [String]) -> String? {
        guard token.hasPrefix("#"), token.count > 1 else { return nil }
        let key = token.dropFirst().replacingOccurrences(of: "-", with: "")
        return categories.first { $0.lowercased().replacingOccurrences(of: " ", with: "").hasPrefix(key) }
    }

    /// "45", "45m", "45min", "1h", "1h30m", "1.5h". Every part is unsigned: "1h-30m" is not a duration.
    public static func parseMinutes(_ s: String) -> Int? {
        let s = s.lowercased()
        if let n = digits(s) { return n }
        if s.hasSuffix("min"), let n = digits(s.dropLast(3)) { return n }
        if s.hasSuffix("m"), !s.contains("h"), let n = digits(s.dropLast()) { return n }
        if let h = s.firstIndex(of: "h") {
            let hourText = s[..<h]
            guard hourText.contains(where: \.isASCIIDigit), hourText.filter({ $0 == "." }).count <= 1,
                  hourText.allSatisfy({ $0.isASCIIDigit || $0 == "." }),
                  let hours = Double(hourText),
                  let hourMinutes = Int(exactly: (hours * 60).rounded(.towardZero)) else { return nil }
            let suffix = s[s.index(after: h)...]
            let rest = suffix.hasSuffix("m") ? suffix.dropLast() : suffix
            guard let minutes = rest.isEmpty ? 0 : digits(rest) else { return nil }
            let (total, overflow) = hourMinutes.addingReportingOverflow(minutes)
            return overflow ? nil : total
        }
        return nil
    }

    /// A whole number written only with ASCII digits, so no sign, space or exponent slips through.
    private static func digits(_ text: some StringProtocol) -> Int? {
        guard !text.isEmpty, text.allSatisfy(\.isASCIIDigit) else { return nil }
        return Int(text)
    }

    private static func day(_ word: String, today: DayKey) -> When? {
        switch word {
        case "today": return .day(today)
        case "tomorrow", "tmr": return .day(today.adding(days: 1))
        case "inbox", "someday": return .inbox
        default: break
        }
        // No "sun" or "sat": they're words too ("Watch the sun", "SAT prep").
        let names = ["sunday": 0, "mon": 1, "monday": 1, "tue": 2, "tues": 2, "tuesday": 2,
                     "wed": 3, "wednesday": 3, "thu": 4, "thurs": 4, "thursday": 4, "fri": 5, "friday": 5,
                     "saturday": 6]
        guard let target = names[word] else { return nil }
        let weekday = Calendar.current.component(.weekday, from: today.startDate) - 1
        let ahead = (target - weekday + 7) % 7
        return .day(today.adding(days: ahead == 0 ? 7 : ahead))
    }
}

private extension Character {
    var isASCIIDigit: Bool { ("0"..."9").contains(self) }
}
