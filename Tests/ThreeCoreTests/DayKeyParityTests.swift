import Foundation
import GRDB
import Testing
@testable import ThreeCore

/// DayKey used to format and parse through a DateFormatter. These tests pin the calendar-based
/// implementation to that formatter's behaviour, so the faster code cannot drift from it.
struct DayKeyParityTests {
    /// The formatter DayKey used before it switched to calendar components.
    private static func referenceFormatter(_ timeZone: TimeZone = TimeZone(secondsFromGMT: 0)!) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.isLenient = false
        return formatter
    }

    private static func referenceParse(_ raw: String, _ formatter: DateFormatter) -> String? {
        guard raw.count == 10, let date = formatter.date(from: raw), formatter.string(from: date) == raw else { return nil }
        return raw
    }

    @Test func rejectsMalformedAndImpossibleDates() {
        let invalid = [
            "", "2026-02-30", "2026-02-29", "2026-13-01", "2026-00-10", "2026-01-00", "2026-04-31", "2026-01-32",
            "2026-1-05", "2026-01-5", "+026-01-05", "-026-01-05", " 2026-01-0", "2026-01-05\n", "2026/01/05",
            "2026-01-05T00", "20260105", "2026_01_05", "0000-01-01",
            "\u{0662}\u{0660}\u{0662}\u{0666}-01-05", // Arabic-Indic digits
            "\u{FF12}\u{FF10}\u{FF12}\u{FF16}-01-05", // fullwidth digits
            "2026-01-0\u{0665}", "2026-01-05\u{0301}", "2026-01-0\u{0301}5",
        ]
        let formatter = Self.referenceFormatter()
        for raw in invalid {
            #expect(DayKey(raw) == nil, "\(raw.debugDescription) should be rejected")
            #expect(Self.referenceParse(raw, formatter) == nil, "\(raw.debugDescription) was accepted by the old formatter")
        }
        for raw in ["2024-02-29", "2000-02-29", "0001-01-01", "0999-12-31", "9999-12-31"] {
            #expect(DayKey(raw)?.rawValue == raw)
        }
        #expect(DayKey("1900-02-29") == nil)
    }

    @Test func parsingMatchesTheOldFormatterOnEveryMonthAndDayShape() {
        let formatter = Self.referenceFormatter()
        for year in [0, 1, 4, 99, 999, 1000, 1500, 1582, 1583, 1600, 1900, 2000, 2024, 2026, 2100, 9999] {
            for month in 0...13 {
                for day in 0...32 {
                    let raw = String(format: "%04d-%02d-%02d", year, month, day)
                    #expect(DayKey(raw)?.rawValue == Self.referenceParse(raw, formatter), "\(raw)")
                }
            }
        }
    }

    @Test func yearsBeforeOneThousandStayZeroPadded() throws {
        let utc = TimeZone(secondsFromGMT: 0)!
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        let date = try #require(calendar.date(from: DateComponents(year: 999, month: 3, day: 4, hour: 12)))
        #expect(Self.referenceFormatter(utc).string(from: date) == "0999-03-04")
        #expect(DayKey(date, calendar: calendar).rawValue == "0999-03-04")
        let day = try #require(DayKey("0999-03-04"))
        #expect(day.rawValue == "0999-03-04")
        #expect(day.adding(days: 1).rawValue == "0999-03-05")
        #expect(try #require(DayKey("0009-12-31")).adding(days: 1).rawValue == "0010-01-01")
    }

    /// The old formatter wrote year 10000 as five digits and could still do arithmetic on it,
    /// though it refused to parse such a string. Keep both halves of that.
    @Test func yearsPastNineThousandNineHundredNinetyNineWidenAndStillDoArithmetic() throws {
        let utc = TimeZone(secondsFromGMT: 0)!
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        let date = try #require(calendar.date(from: DateComponents(year: 10_000, month: 1, day: 1, hour: 12)))
        let formatter = Self.referenceFormatter(utc)
        let day = DayKey(date, calendar: calendar)
        #expect(day.rawValue == formatter.string(from: date))
        #expect(day.rawValue == "10000-01-01")
        #expect(day.adding(days: 1).rawValue == "10000-01-02")
        #expect(day.adding(days: -1).rawValue == "9999-12-31")
        #expect(day.civilDate == formatter.date(from: "10000-01-01"))
        #expect(day.startDate(in: utc) == calendar.startOfDay(for: date))
        #expect(DayKey("10000-01-01") == nil)
        #expect(Self.referenceParse("10000-01-01", formatter) == nil)
    }

    @Test func civilDateOfAnInstantMatchesTheFormatterInEveryTimeZone() throws {
        let identifiers: [Calendar.Identifier] = [.gregorian, .japanese, .buddhist, .hebrew, .persian, .islamicUmmAlQura, .chinese]
        let start = try #require(DayKey("2024-01-01")).civilDate.addingTimeInterval(-2 * 86_400)
        let end = try #require(DayKey("2028-01-01")).civilDate
        var checked = 0
        for (index, id) in (TimeZone.knownTimeZoneIdentifiers + ["UTC"]).enumerated() {
            let zone = try #require(TimeZone(identifier: id))
            let formatter = Self.referenceFormatter(zone)
            var calendar = Calendar(identifier: identifiers[index % identifiers.count])
            calendar.timeZone = zone
            var instants: [Date] = []
            var cursor = start
            while let transition = zone.nextDaylightSavingTimeTransition(after: cursor), transition < end {
                for offset in [-3_601.0, -3_600, -1, 0, 1, 3_599, 3_600] { instants.append(transition.addingTimeInterval(offset)) }
                let local = DayKey(transition, calendar: calendar)
                for day in [local.adding(days: -1), local, local.adding(days: 1)] {
                    let midnight = day.startDate(in: zone)
                    for offset in [-1.0, 0, 1] { instants.append(midnight.addingTimeInterval(offset)) }
                }
                cursor = transition
            }
            for step in stride(from: 0, to: 1_461, by: 17) {
                let midnight = try #require(DayKey("2024-01-01")).adding(days: step).startDate(in: zone)
                for offset in [-1.0, 0, 1, 86_399] { instants.append(midnight.addingTimeInterval(offset)) }
            }
            for instant in instants {
                #expect(DayKey(instant, calendar: calendar).rawValue == formatter.string(from: instant), "\(id) \(instant)")
                checked += 1
            }
        }
        #expect(checked > 100_000)
    }

    @Test func localMidnightMatchesTheOldAlgorithmAcrossDaylightSavingDays() throws {
        let utcFormatter = Self.referenceFormatter()
        var civil = Calendar(identifier: .gregorian)
        civil.timeZone = TimeZone(secondsFromGMT: 0)!
        func oldStartDate(_ day: DayKey, _ zone: TimeZone) throws -> Date {
            let components = civil.dateComponents([.year, .month, .day], from: try #require(utcFormatter.date(from: day.rawValue)))
            var local = Calendar(identifier: .gregorian)
            local.timeZone = zone
            return try #require(local.date(from: components))
        }
        let start = try #require(DayKey("2024-01-01")).civilDate
        let end = try #require(DayKey("2028-01-01")).civilDate
        for id in TimeZone.knownTimeZoneIdentifiers + ["UTC"] {
            let zone = try #require(TimeZone(identifier: id))
            var local = Calendar(identifier: .gregorian)
            local.timeZone = zone
            var days: Set<DayKey> = [try #require(DayKey("2011-12-30")), try #require(DayKey("2011-12-31"))]
            var cursor = start
            while let transition = zone.nextDaylightSavingTimeTransition(after: cursor), transition < end {
                let day = DayKey(transition, calendar: local)
                days.formUnion([day.adding(days: -1), day, day.adding(days: 1)])
                cursor = transition
            }
            for day in days {
                #expect(day.startDate(in: zone) == (try oldStartDate(day, zone)), "\(id) \(day)")
            }
        }
        // Chile springs forward at local midnight, so 2024-09-08 has no 00:00.
        let santiago = try #require(TimeZone(identifier: "America/Santiago"))
        let skipped = try #require(DayKey("2024-09-08"))
        #expect(skipped.startDate(in: santiago) == (try oldStartDate(skipped, santiago)))
        #expect(skipped.startDate == skipped.startDate(in: .current))
    }

    @Test func everyDayRoundTripsThroughArithmeticAndStorage() throws {
        let formatter = Self.referenceFormatter()
        var civil = Calendar(identifier: .gregorian)
        civil.timeZone = TimeZone(secondsFromGMT: 0)!
        var day = try #require(DayKey("1999-12-25"))
        var reference = try #require(formatter.date(from: day.rawValue))
        while day.rawValue < "2030-01-05" {
            #expect(DayKey(day.rawValue) == day)
            #expect(day.civilDate == reference)
            #expect(day.adding(days: 1).adding(days: -1) == day)
            #expect(day.adding(days: 400).rawValue == formatter.string(from: civil.date(byAdding: .day, value: 400, to: reference)!))
            #expect(try JSONDecoder().decode(DayKey.self, from: JSONEncoder().encode(day)) == day)
            #expect(DayKey.fromDatabaseValue(day.databaseValue) == day)
            reference = try #require(civil.date(byAdding: .day, value: 1, to: reference))
            let next = day.adding(days: 1)
            #expect(next.rawValue == formatter.string(from: reference))
            #expect(next > day)
            day = next
        }
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(DayKey.self, from: Data(#""2026-02-30""#.utf8)) }
        #expect(DayKey.fromDatabaseValue("2026-13-01".databaseValue) == nil)
    }
}
