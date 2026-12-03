import Foundation
import GRDB

/// A local calendar date, "yyyy-MM-dd". Plans are keyed by this, never by a `Date`,
/// so a task can't drift across midnight or a timezone change.
public struct DayKey: Hashable, Codable, Comparable, CustomStringConvertible, Sendable {
    public let rawValue: String

    /// Accepts only a real Gregorian date written as exactly "yyyy-MM-dd" in ASCII digits.
    /// `date(from:)` is lenient (02-30 becomes 03-02), so the date is read back and compared.
    public init?(_ raw: String) {
        guard raw.utf8.count == 10, let (year, month, day) = Self.fields(raw),
              let date = Self.civilCalendar.date(from: DateComponents(year: year, month: month, day: day)) else { return nil }
        let parsed = Self.civilCalendar.dateComponents([.year, .month, .day], from: date)
        guard parsed.year == year, parsed.month == month, parsed.day == day else { return nil }
        rawValue = raw
    }

    /// The Gregorian civil date of `date` in `calendar`'s time zone, whatever the calendar's identifier.
    public init(_ date: Date, calendar: Calendar = .current) {
        var civil = Self.civilCalendar
        civil.timeZone = calendar.timeZone
        let parts = civil.dateComponents([.year, .month, .day], from: date)
        rawValue = Self.format(year: parts.year!, month: parts.month!, day: parts.day!)
    }

    public static var today: DayKey { DayKey(Date()) }

    public func adding(days: Int) -> DayKey {
        DayKey(Self.civilCalendar.date(byAdding: .day, value: days, to: civilDate)!, calendar: Self.civilCalendar)
    }

    /// Local midnight in the current time zone; where DST skips midnight, whatever `Calendar.date(from:)` resolves it to.
    public var startDate: Date { startDate(in: .current) }

    func startDate(in timeZone: TimeZone) -> Date {
        var local = Self.civilCalendar
        local.timeZone = timeZone
        return local.date(from: components)!
    }

    /// Gregorian in UTC: the time base for civil-day arithmetic. Calendar is a value type, so this is safe to share.
    static let civilCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }()

    /// Midnight UTC of this date, for arithmetic in `civilCalendar`.
    var civilDate: Date { Self.civilCalendar.date(from: components)! }

    private var components: DateComponents {
        let (year, month, day) = Self.fields(rawValue)!
        return DateComponents(year: year, month: month, day: day)
    }

    /// Reads "yyyy-MM-dd" in ASCII digits. The year may be longer than four digits, because
    /// `init(_:calendar:)` writes years past 9999 that way; only `init?(_:)` insists on ten bytes.
    private static func fields(_ raw: String) -> (Int, Int, Int)? {
        let monthStart = raw.utf8.count - 5
        guard monthStart >= 5 else { return nil }
        var values = (0, 0, 0)
        for (offset, byte) in raw.utf8.enumerated() {
            if offset == monthStart - 1 || offset == monthStart + 2 {
                guard byte == UInt8(ascii: "-") else { return nil }
                continue
            }
            guard (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) else { return nil }
            let digit = Int(byte - UInt8(ascii: "0"))
            if offset < monthStart { values.0 = values.0 * 10 + digit }
            else if offset < monthStart + 2 { values.1 = values.1 * 10 + digit }
            else { values.2 = values.2 * 10 + digit }
        }
        return values
    }

    private static func format(year: Int, month: Int, day: Int) -> String {
        func padded(_ value: Int, _ width: Int) -> String {
            let digits = String(value)
            return digits.count >= width ? digits : String(repeating: "0", count: width - digits.count) + digits
        }
        return "\(padded(year, 4))-\(padded(month, 2))-\(padded(day, 2))"
    }

    public var description: String { rawValue }
    public static func < (a: DayKey, b: DayKey) -> Bool { a.rawValue < b.rawValue }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let day = DayKey(raw) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Use a valid yyyy-MM-dd date.")
        }
        self = day
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(rawValue)
    }
}

extension DayKey: DatabaseValueConvertible {
    public var databaseValue: DatabaseValue { rawValue.databaseValue }
    public static func fromDatabaseValue(_ dbValue: DatabaseValue) -> DayKey? {
        String.fromDatabaseValue(dbValue).flatMap(DayKey.init)
    }
}

public struct Category: Codable, Hashable, Identifiable, FetchableRecord, PersistableRecord, Sendable {
    public static let databaseTableName = "category"
    public var id: String
    public var name: String
    public var colorHex: String
    public var position: Int
    public var archived: Bool
    public var updatedAt: Date
    public var deletedAt: Date?
}

public enum PlanStatus: String, Codable, Sendable, DatabaseValueConvertible {
    case draft, committed, closed
}

public enum Source: String, Codable, Sendable, DatabaseValueConvertible {
    case app, cli, mcp, routine
}

public struct DayPlan: Codable, Hashable, Identifiable, FetchableRecord, PersistableRecord, Sendable {
    public static let databaseTableName = "dayPlan"
    public var id: String
    public var day: DayKey
    public var status: PlanStatus
    public var source: Source
    public var createdAt: Date
    public var committedAt: Date?
    public var updatedAt: Date
    public var deletedAt: Date?
}

public enum TaskStatus: String, Codable, Sendable, CaseIterable, DatabaseValueConvertible {
    case todo, active, done, partial, dropped, carried

    public var isOpen: Bool { self == .todo || self == .active || self == .partial }
}

extension TaskStatus {
    /// Whether a task in this status takes one of the day's five slots and its planned minutes.
    /// Dropped work was let go and carried work lives on as its copy, so neither counts.
    public var countsTowardPlan: Bool { self != .dropped && self != .carried }
}

public struct FocusTask: Codable, Hashable, Identifiable, FetchableRecord, PersistableRecord, Sendable {
    public static let databaseTableName = "task"
    public var id: String
    /// nil while the task sits in the inbox, unplanned.
    public var dayPlanId: String?
    public var position: Int
    public var title: String
    public var categoryId: String
    public var blockMinutes: Int
    public var scheduledStart: Date?
    public var strict: Bool
    public var status: TaskStatus
    public var linearRef: String?
    public var notes: String
    public var createdBy: Source
    public var updatedAt: Date
    public var deletedAt: Date?
    public var carriedFromTaskId: String? = nil
}

public enum SessionKind: String, Codable, Sendable, DatabaseValueConvertible {
    case focus, `break`
}

public enum EndReason: String, Codable, Sendable, DatabaseValueConvertible {
    case completed, stopped
}

public enum Outcome: String, Codable, Sendable, CaseIterable, DatabaseValueConvertible {
    case done, progress, stuck
}

public enum FocusRating: Int, Codable, Sendable, CaseIterable, DatabaseValueConvertible {
    case scattered = 1, okay = 2, focused = 3
}

public enum FocusContinuation: Sendable {
    case stop
    case `break`
    case task(String)
}

/// What follows a finished focus block, with the break choice it implies. Only the legal pairs exist, so a break
/// can't be "taken" without starting one, or "skipped" while one starts.
public enum FocusEnding: Equatable, Sendable {
    /// Stop. No break choice is recorded.
    case stop
    /// Stop, and record that the suggested break was skipped.
    case stopSkippingBreak
    /// Start the suggested break, recorded as taken.
    case takeBreak
    /// Start this task straight away, recording the break as skipped.
    case startTask(String)

    public var breakDecision: BreakDecision? {
        switch self {
        case .stop: nil
        case .stopSkippingBreak, .startTask: .skipped
        case .takeBreak: .taken
        }
    }

    /// The older continuation plus break decision, refusing a pair that disagrees.
    public init(_ continuation: FocusContinuation, breakDecision: BreakDecision?) throws {
        switch (continuation, breakDecision) {
        case (.stop, nil): self = .stop
        case (.stop, .skipped?): self = .stopSkippingBreak
        case (.stop, .taken?): throw ThreeError.invalid("Start a break to record it as taken.")
        case (.break, nil), (.break, .taken?): self = .takeBreak
        case (.task(let id), nil), (.task(let id), .skipped?): self = .startTask(id)
        case (.break, .skipped?), (.task, .taken?): throw ThreeError.invalid("The break decision does not match the continuation.")
        }
    }
}

/// One timer run. At most one row has `endedAt == nil`; that row is the running timer.
public struct Session: Codable, Hashable, Identifiable, FetchableRecord, PersistableRecord, Sendable {
    public static let databaseTableName = "session"
    public var id: String
    public var taskId: String?
    public var kind: SessionKind
    public var plannedSeconds: Int
    public var startedAt: Date
    public var pausedAt: Date?
    public var pausedSeconds: Int
    public var endedAt: Date?
    public var endReason: EndReason?
    public var outcome: Outcome?
    public var focusRating: FocusRating?
    public var note: String?
    public var updatedAt: Date
    public var reflectionPending: Bool = false
    public var recoveryTrimSeconds: TimeInterval = 0

    public var isRunning: Bool { endedAt == nil }
    public var isPaused: Bool { pausedAt != nil }

    /// A pause longer than this ends the session as stopped (PRODUCT §6). The same bound lets go of blocking,
    /// so the timer and the blocker end a forgotten pause at the same instant.
    public static let pauseLimit: TimeInterval = BlockPolicy.staleSessionGrace

    /// When a paused running session ends on its own; nil unless it is running and paused.
    public var pauseExpiry: Date? {
        guard isRunning, let pausedAt else { return nil }
        return pausedAt.addingTimeInterval(Self.pauseLimit)
    }

    /// Whether the pause has reached its limit at `now`. At exactly the limit it has.
    public func pauseHasExpired(at now: Date) -> Bool {
        pauseExpiry.map { now >= $0 } ?? false
    }

    /// Seconds of actual work, excluding pauses, up to `now` (or the end).
    public func elapsed(at now: Date) -> TimeInterval {
        max(0, recordedElapsed(at: now) - recoveryTrimSeconds)
    }

    func recordedElapsed(at now: Date) -> TimeInterval {
        let end = endedAt ?? pausedAt ?? now
        return max(0, end.timeIntervalSince(startedAt) - TimeInterval(pausedSeconds))
    }

    /// Negative once the block has overrun.
    public func remaining(at now: Date) -> TimeInterval {
        TimeInterval(plannedSeconds) - elapsed(at: now)
    }

    /// Wall-clock moment the block ends, if it keeps running unpaused.
    public var plannedEnd: Date {
        startedAt.addingTimeInterval(TimeInterval(plannedSeconds + pausedSeconds) + recoveryTrimSeconds)
    }

    enum CodingKeys: String, CodingKey {
        case id, taskId, kind, plannedSeconds, startedAt, pausedAt, pausedSeconds, endedAt, endReason
        case outcome, focusRating, note, updatedAt, reflectionPending, recoveryTrimSeconds
    }
}

extension Session {
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        taskId = try values.decodeIfPresent(String.self, forKey: .taskId)
        kind = try values.decode(SessionKind.self, forKey: .kind)
        plannedSeconds = try values.decode(Int.self, forKey: .plannedSeconds)
        startedAt = try values.decode(Date.self, forKey: .startedAt)
        pausedAt = try values.decodeIfPresent(Date.self, forKey: .pausedAt)
        pausedSeconds = try values.decode(Int.self, forKey: .pausedSeconds)
        endedAt = try values.decodeIfPresent(Date.self, forKey: .endedAt)
        endReason = try values.decodeIfPresent(EndReason.self, forKey: .endReason)
        outcome = try values.decodeIfPresent(Outcome.self, forKey: .outcome)
        focusRating = try values.decodeIfPresent(FocusRating.self, forKey: .focusRating)
        note = try values.decodeIfPresent(String.self, forKey: .note)
        updatedAt = try values.decode(Date.self, forKey: .updatedAt)
        reflectionPending = try values.decodeIfPresent(Bool.self, forKey: .reflectionPending) ?? false
        recoveryTrimSeconds = try values.decodeIfPresent(TimeInterval.self, forKey: .recoveryTrimSeconds) ?? 0
    }
}

/// A checklist item under a task: the first small step, the next one.
public struct Step: Codable, Hashable, Identifiable, FetchableRecord, PersistableRecord, Sendable {
    public static let databaseTableName = "step"
    public var id: String
    public var taskId: String
    public var position: Int
    public var title: String
    public var done: Bool
    public var updatedAt: Date
}

/// Timer defaults, shared by the app and the CLI through the database.
public struct Preferences: Codable, Hashable, Sendable {
    public var sessionMinutes = 45
    public var shortBreakMinutes = 5
    public var longBreakMinutes = 15
    public var longBreakAfterMinutes = 100
    public var defaultBlockMinutes = 60

    public init() {}
}
