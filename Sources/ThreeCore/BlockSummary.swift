import Foundation

// What every blocking surface (the app's Settings, menu bar and overlay, and `three block`) derives from a
// BlockStatus the same way. Wording stays with each surface; the facts live here.

extension BlockRule {
    public var isSite: Bool {
        if case .domain = target { return true }
        return false
    }

    public var domain: BlockDomain? {
        if case .domain(let d) = target { return d }
        return nil
    }

    public var bundleID: AppBundleID? {
        if case .app(let id) = target { return id }
        return nil
    }
}

extension BrowserConnection {
    /// Live, allowed on every site and running this build's extension. Anything less can't redirect a tab.
    public func canBlock(at now: Date) -> Bool {
        isLive(at: now) && hostAccess && extensionVersion == ChromeExtension.version
    }
}

extension BlockStatus {
    /// Live profiles that can block sites right now.
    public func workingBrowsers(at now: Date) -> [BrowserConnection] { browsers.filter { $0.canBlock(at: now) } }

    /// What an Unblock for 5 Minutes menu lists: every rule in force, each openable or covered by a broader one, then
    /// the rules already open. Empty while blocking is off or the running task is strict, so those menus offer nothing.
    public var unblockOptions: [UnblockOption] {
        guard policy.isActive, !policy.strict else { return [] }
        let blocked = policy.blocked.map { rule in
            policy.coveringRule(for: rule).map { UnblockOption.covered(rule, by: $0) } ?? .available(rule)
        }
        let open = policy.exceptions.compactMap { e in
            rules.first { $0.id == e.ruleId }.map { UnblockOption.alreadyOpen($0, until: e.expiresAt) }
        }
        return blocked + open
    }

    /// The rule with this id if it can be opened now. A menu can outlive the status it was drawn from.
    public func availableRule(id: String) -> BlockRule? {
        unblockOptions.lazy.compactMap(\.availableRule).first { $0.id == id }
    }
}

/// One rule in an Unblock for 5 Minutes menu, and whether it can be opened now.
public enum UnblockOption: Hashable, Identifiable, Sendable {
    case available(BlockRule)
    /// A broader rule also blocks this site, so opening it alone wouldn't help.
    case covered(BlockRule, by: BlockRule)
    case alreadyOpen(BlockRule, until: Date)

    public var availableRule: BlockRule? {
        guard case .available(let rule) = self else { return nil }
        return rule
    }

    public var id: String {
        switch self {
        case .available(let rule), .covered(let rule, _): rule.id
        case .alreadyOpen(let rule, _): "open-\(rule.id)"
        }
    }
}

/// Focus-hours windows that share a start and end, shown and edited as one row. Stored one per weekday.
public struct FocusHoursGroup: Identifiable, Equatable, Sendable {
    public let ids: [String]
    public let days: [Weekday]
    public let start: ClockTime
    public let end: ClockTime

    public init(ids: [String], days: [Weekday], start: ClockTime, end: ClockTime) {
        self.ids = ids
        self.days = days
        self.start = start
        self.end = end
    }

    public var id: String { ids.joined(separator: ",") }

    /// Runs past midnight into the next day: an end at or before the start, as `FocusWindow` and the policy count it.
    /// A window ending at 24:00 ends at midnight, not past it.
    public var isOvernight: Bool { end <= start }

    /// The end falls on the next calendar day: overnight, or exactly midnight (24:00).
    public var endsNextDay: Bool { isOvernight || end.minutes == 1440 }

    /// Windows grouped by start and end, in the order each pair first appears, days sorted within a group.
    public static func groups(_ windows: [FocusWindow]) -> [FocusHoursGroup] {
        var order: [String] = []
        var found: [String: [FocusWindow]] = [:]
        for w in windows {
            let key = "\(w.start.minutes)-\(w.end.minutes)"
            if found[key] == nil { order.append(key) }
            found[key, default: []].append(w)
        }
        return order.map { key in
            let ws = found[key]!.sorted { $0.weekday < $1.weekday }
            return FocusHoursGroup(ids: ws.map(\.id), days: ws.map(\.weekday), start: ws[0].start, end: ws[0].end)
        }
    }

    public var daySpan: DaySpan { DaySpan(days) }
}

/// How a set of weekdays reads: every day, the weekend, an unbroken run of three or more, or a list.
public enum DaySpan: Equatable, Sendable {
    case everyDay
    case weekends
    case run(Weekday, Weekday)
    case list([Weekday])

    public init(_ days: [Weekday]) {
        let sorted = Array(Set(days)).sorted()
        if sorted.count == 7 {
            self = .everyDay
        } else if sorted == [.saturday, .sunday] {
            self = .weekends
        } else if sorted.count >= 3, sorted.last!.rawValue - sorted.first!.rawValue == sorted.count - 1 {
            self = .run(sorted.first!, sorted.last!)
        } else {
            self = .list(sorted)
        }
    }
}
