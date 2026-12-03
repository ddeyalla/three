import Foundation
import GRDB

/// A settings value kept as JSON under one key of the `preference` table: the timer defaults, scheduled
/// planning and day closing. Reading, validating and saving go through `Store.stored` and `Store.save`, so
/// every key follows the same rules and states what an unreadable stored value does.
protocol StoredPreference: Codable, Equatable {
    static var key: String { get }
    static var whenUnreadable: UnreadablePreference { get }
    init()
    /// Refuses a value that may not be saved.
    func validate() throws
}

enum UnreadablePreference {
    /// A stored value that does not decode reads as the defaults. A decoded value is trusted as written, since
    /// saving already validated it. For settings where a wrong default only costs a preference.
    case useDefaults
    /// A stored value that does not decode or validate is an error. For settings that start work on their own,
    /// where silently falling back would run something the person did not choose.
    case refuse
}

extension Store {
    func stored<Value: StoredPreference>(_: Value.Type, _ db: Database) throws -> Value {
        guard let json = try String.fetchOne(db, sql: "SELECT value FROM preference WHERE key = ?", arguments: [Value.key]) else {
            return Value()
        }
        switch Value.whenUnreadable {
        case .useDefaults:
            return (try? JSONDecoder().decode(Value.self, from: Data(json.utf8))) ?? Value()
        case .refuse:
            let value = try JSONDecoder().decode(Value.self, from: Data(json.utf8))
            try value.validate()
            return value
        }
    }

    func save<Value: StoredPreference>(_ value: Value, _ db: Database) throws {
        try value.validate()
        let json = String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
        try db.execute(sql: "INSERT INTO preference(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                       arguments: [Value.key, json])
    }

    /// Validates first, so a refused value never opens a write.
    func save<Value: StoredPreference>(_ value: Value) throws {
        try value.validate()
        try write { try save(value, $0) }
    }
}

extension Preferences: StoredPreference {
    static let key = "timer"
    static let whenUnreadable = UnreadablePreference.useDefaults

    func validate() throws {
        let checks = [(sessionMinutes, 5...240), (shortBreakMinutes, 1...60), (longBreakMinutes, 1...120),
                      (longBreakAfterMinutes, 15...600), (defaultBlockMinutes, 5...480)]
        guard checks.allSatisfy({ $0.1.contains($0.0) }) else { throw ThreeError.invalid("That length is out of range.") }
    }
}

extension PlanningSettings: StoredPreference {
    static let key = "planning"
    static let whenUnreadable = UnreadablePreference.refuse
}

extension DayCloseSettings: StoredPreference {
    static let key = "dayClose"
    static let whenUnreadable = UnreadablePreference.refuse
}

extension ClockTime {
    /// Exactly "HH:mm" within the day, 00:00 through 23:59: the stored form of a daily time.
    init?(dailyTime text: String) {
        guard text.utf8.count == 5, let time = ClockTime(parsing: text), time.minutes < 1440 else { return nil }
        self = time
    }

    /// A minute within the day, 0 through 1439.
    init?(minuteOfDay minutes: Int) {
        guard minutes < 1440, let time = ClockTime(minutes: minutes) else { return nil }
        self = time
    }

    /// Whether the local clock at `now` has reached this time today.
    func isReached(at now: Date, calendar: Calendar) -> Bool {
        let parts = calendar.dateComponents([.hour, .minute], from: now)
        return (parts.hour ?? 0) * 60 + (parts.minute ?? 0) >= minutes
    }
}
