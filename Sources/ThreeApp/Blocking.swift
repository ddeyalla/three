import AppKit
import ThreeCore

/// The blocker as this Mac can enforce it at one instant: the Store's status, read at `now`.
/// Every blocking surface (Settings, the menu bar, Now, the overlay) reads its words from here.
struct BlockingState {
    let status: BlockStatus
    let now: Date
    var failedAppRuleIDs: Set<String> = []

    var policy: BlockPolicy { status.policy }

    /// Live profiles that can act on every site and run this build's extension. Anything less can't redirect a tab.
    var workingProfiles: [BrowserConnection] { status.workingBrowsers(at: now) }

    var blockedSites: [BlockRule] { policy.blocked.filter(\.isSite) }
    var blockedApps: [BlockRule] { policy.blocked.filter { !$0.isSite } }
    var failedApps: [BlockRule] { blockedApps.filter { failedAppRuleIDs.contains($0.id) } }
    private var enforcedApps: [BlockRule] { blockedApps.filter { !failedAppRuleIDs.contains($0.id) } }

    /// Something is really stopped right now: an app (Three hides apps while it runs) or a site in a working profile.
    var isEnforcing: Bool { !enforcedApps.isEmpty || (!blockedSites.isEmpty && !workingProfiles.isEmpty) }

    /// Blocking is on and rules are in force, but nothing on this Mac can enforce them.
    var isDegraded: Bool { policy.isActive && !policy.blocked.isEmpty && !isEnforcing }

    /// What an Unblock for 5 Minutes menu lists; empty while blocking is off or the running task is strict.
    var unblockOptions: [UnblockOption] { status.unblockOptions }

    /// The rule with this id if it can be opened now. A menu can outlive the state it was drawn from.
    func availableRule(id: String) -> BlockRule? { status.availableRule(id: id) }

    /// The Settings status value: "Off", "On until 3:45 PM", or that sites aren't being blocked.
    var value: String {
        guard policy.isActive else { return "Off" }
        if isDegraded {
            if failedApps.isEmpty { return "On, websites not blocked" }
            return blockedSites.isEmpty ? "On, apps not hidden" : "On, nothing blocked"
        }
        return policy.until.map { "On until \(Format.until($0, now: now))" } ?? "On"
    }

    /// The menu-bar popover's line while blocking is on.
    var headline: String {
        if isDegraded {
            if failedApps.isEmpty { return "Websites aren't blocked" }
            return blockedSites.isEmpty ? "Apps couldn't be hidden" : "Nothing is blocked"
        }
        return policy.until.map { "Blocking until \(Format.until($0, now: now))" } ?? "Blocking"
    }

    /// One sentence under the value: why it's on, what it covers and any open exceptions; or what turns it on.
    var detail: String {
        guard policy.isActive else {
            guard status.rules.contains(where: \.enabled) else { return "Add a website or app to block during focus." }
            // While off, the only change the clock can bring is the next focus hours.
            guard let next = policy.nextChange else { return "Turns on when you start a focus session." }
            return "Turns on with your next focus session, or \(Format.until(next, now: now))."
        }
        if isDegraded {
            var parts: [String] = []
            if !blockedSites.isEmpty { parts.append(chromeProblem) }
            if let appProblem { parts.append(appProblem) }
            return (parts + [reason]).joined(separator: " · ")
        }
        var parts = [reason]
        if let coverage { parts.append(coverage) }
        if policy.strict { parts.append("Unblocking off for this task") }
        for e in policy.exceptions {
            guard let rule = status.rules.first(where: { $0.id == e.ruleId }) else { continue }
            parts.append("\(rule.name) open until \(Format.time(e.expiresAt))")
        }
        return parts.joined(separator: " · ")
    }

    /// The focus session, when it is what keeps blocking on longest. Otherwise focus hours do.
    var owningFocus: FocusCover? {
        guard let focus = policy.focus, (policy.focusHours?.end).map({ $0 < focus.until }) ?? true else { return nil }
        return focus
    }

    /// Why blocking is on, named for whichever reason keeps it on longest.
    var reason: String {
        guard let focus = owningFocus else { return "Focus hours" }
        return switch focus.phase {
        case .running: "This focus session"
        case .paused: "Paused focus session"
        case .overrun: "Focus session past its end"
        }
    }

    /// What really enforces the rules in force, from live facts only. Chrome can't say how many profiles exist,
    /// so this counts connected ones and never claims all of them.
    var coverage: String? {
        let sites = !blockedSites.isEmpty, apps = !enforcedApps.isEmpty
        let profiles = workingProfiles.count
        let chrome = "Chrome (\(profiles) profile\(profiles == 1 ? "" : "s"))"
        let covered: String? = switch (sites, apps) {
        case (true, true): profiles > 0 ? "\(chrome) and apps" : "Apps only. Websites aren't blocked."
        case (true, false): profiles > 0 ? chrome : nil
        case (false, true): "Apps only"
        case (false, false): nil
        }
        let parts = [covered, appProblem].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var appProblem: String? {
        guard !failedApps.isEmpty else { return nil }
        return "\(failedApps.map(\.name).joined(separator: ", ")) couldn't be hidden"
    }

    /// Why no profile can block sites.
    var chromeProblem: String {
        let live = status.liveBrowsers(at: now)
        if live.isEmpty { return "Chrome isn't connected, so websites aren't blocked" }
        if live.contains(where: { $0.extensionVersion != ChromeExtension.version }) {
            return "The Chrome extension needs an update, so websites aren't blocked"
        }
        return "Chrome hasn't let the extension act on all sites, so websites aren't blocked"
    }
}

extension BlockRule {
    /// The domain, or the app's name when it's installed.
    var name: String {
        switch target {
        case .domain(let d): d.rawValue
        case .app(let id): InstalledApp(id)?.name ?? id.rawValue
        }
    }
}

/// An app on this Mac, found by bundle identifier through Launch Services.
struct InstalledApp {
    let url: URL

    init?(_ id: AppBundleID) {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id.rawValue) else { return nil }
        self.url = url
    }

    var name: String { FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "") }
    var icon: NSImage { NSWorkspace.shared.icon(forFile: url.path) }
}

/// Chrome's connection as Settings shows it, from the manifest file, the profiles heard from and whether Chrome runs.
struct ChromeLink: Equatable {
    enum Action: Equatable { case setUp, remove, none }

    static var chromeIsRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.Chrome").isEmpty
    }

    let value: String
    let detail: String?
    let action: Action
    /// At least one profile can block. "Chrome isn't open" also offers Remove, so the action alone doesn't say this.
    let isConnected: Bool

    init(manifest: ChromeSetup.ManifestStatus, launcher: String, browsers: [BrowserConnection], chromeRunning: Bool, now: Date) {
        let live = browsers.filter { $0.isLive(at: now) }
        let working = live.filter { $0.canBlock(at: now) }
        let profiles = { (n: Int) in "\(n) profile\(n == 1 ? "" : "s")" }
        if manifest == .foreign {
            self.init("Can't connect", "Another app's file is where Chrome looks for Three's connection.", .none)
        } else if !working.isEmpty {
            let broken = live.count - working.count
            self.init("Connected in \(profiles(working.count))",
                      broken > 0 ? "\(profiles(broken)) can't block yet. Check the extension in chrome://extensions." : nil,
                      .remove, connected: true)
        } else if !live.isEmpty {
            if live.contains(where: { $0.extensionVersion != ChromeExtension.version }) {
                self.init("Extension needs an update",
                          "Open chrome://extensions and click the reload button on Three Focus Blocker.", .setUp)
            } else {
                self.init("Needs access to all sites",
                          "In chrome://extensions, open Three Focus Blocker's details and set Site access to On all sites.", .setUp)
            }
        } else if manifest == .missing {
            self.init("Not set up", nil, .setUp)
        } else if case .installed(let path) = manifest, path != launcher {
            self.init("Set up for another copy of Three", "Set it up again so Chrome starts this copy.", .setUp)
        } else if browsers.isEmpty {
            self.init("Waiting for the extension", "Load the extension in Chrome to finish setting up.", .setUp)
        } else if !chromeRunning {
            self.init("Chrome isn't open", nil, .remove)
        } else {
            self.init("Not connected", "Check that Three Focus Blocker is turned on in chrome://extensions.", .setUp)
        }
    }

    private init(_ value: String, _ detail: String?, _ action: Action, connected: Bool = false) {
        self.value = value
        self.detail = detail
        self.action = action
        isConnected = connected
    }
}

extension FocusHoursGroup {
    /// "Mon–Fri", "Weekends", "Every day" or "Mon, Wed, Fri", in the Mac's language.
    static func dayLabel(_ days: [Weekday]) -> String {
        switch DaySpan(days) {
        case .everyDay: "Every day"
        case .weekends: "Weekends"
        case .run(let first, let last): "\(first.short)–\(last.short)"
        case .list(let days): days.map(\.short).joined(separator: ", ")
        }
    }

    /// "10:00 AM – 1:00 PM", with "(next day)" when it ends on the next day, including at midnight: a 12-hour
    /// "12:00 AM" end would otherwise read as the start of the same day.
    var timeLabel: String {
        "\(start.formatted) – \(end.formatted)\(endsNextDay ? " (next day)" : "")"
    }
}

extension Weekday {
    /// `Calendar` counts from Sunday at index 0; ISO weekdays put Monday first.
    private var symbolIndex: Int { rawValue % 7 }
    var short: String { Calendar.current.shortWeekdaySymbols[symbolIndex] }
    var veryShort: String { Calendar.current.veryShortWeekdaySymbols[symbolIndex] }
    var full: String { Calendar.current.weekdaySymbols[symbolIndex] }

    /// The week as the Mac's calendar starts it.
    static var localOrder: [Weekday] {
        let first = Weekday(rawValue: (Calendar.current.firstWeekday + 5) % 7 + 1) ?? .monday
        return (0..<7).map { Weekday(rawValue: (first.rawValue - 1 + $0) % 7 + 1)! }
    }
}

extension ClockTime {
    /// The wall-clock time in the Mac's format, such as "10:00 AM".
    var formatted: String {
        let midnight = Calendar.current.startOfDay(for: Date())
        let date = Calendar.current.date(bySettingHour: minutes / 60 % 24, minute: minutes % 60, second: 0, of: midnight) ?? midnight
        return Format.time(date)
    }

    init(_ date: Date) {
        let c = Calendar.current.dateComponents([.hour, .minute], from: date)
        self = ClockTime(minutes: (c.hour ?? 0) * 60 + (c.minute ?? 0))!
    }

    static func windowEnd(_ date: Date) -> ClockTime {
        let time = ClockTime(date)
        return time.minutes == 0 ? ClockTime(minutes: 1440)! : time
    }

    /// Today at this time, for a time picker.
    var date: Date {
        Calendar.current.date(bySettingHour: minutes / 60 % 24, minute: minutes % 60, second: 0, of: Date()) ?? Date()
    }
}

extension ChromeSetup {
    /// This copy of Three's own helper and extension, and Chrome's data folder. THREE_CHROME_DATA points that folder
    /// elsewhere, so QA and tests never touch a real Chrome profile. Release builds keep it: native QA runs relabelled
    /// release bundles with it (docs/verification/bpro-399-final-review.md), and without it they'd use the real Chrome folder.
    static var forThisApp: ChromeSetup {
        let app = Bundle.main.bundleURL
        let chrome = ProcessInfo.processInfo.environment["THREE_CHROME_DATA"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Google/Chrome")
        return ChromeSetup(launcher: app.appendingPathComponent("Contents/Helpers/three-native-host"),
                           bundledExtension: app.appendingPathComponent("Contents/Resources/ChromeExtension"),
                           extensionFolder: Store.defaultURL.deletingLastPathComponent().appendingPathComponent("ChromeExtension"),
                           browserDataFolder: chrome)
    }

    /// True when Chrome would start this copy's helper and the folder Chrome loads holds this build's extension.
    var isCurrent: Bool {
        manifestStatus() == .installed(path: launcher.path) && extensionCopyMatches
    }

    /// Every file of the bundled extension is in the copy, byte for byte, so a stale or edited copy with the same
    /// version still offers Update Connection. Extra files, such as Finder's .DS_Store, are never loaded and don't count.
    var extensionCopyMatches: Bool {
        guard let walk = FileManager.default.enumerator(atPath: bundledExtension.path) else { return false }
        var files = 0
        for case let relative as String in walk where walk.fileAttributes?[.type] as? FileAttributeType == .typeRegular {
            let copy = extensionFolder.appendingPathComponent(relative)
            guard (try? copy.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == false,
                  let expected = try? Data(contentsOf: bundledExtension.appendingPathComponent(relative)),
                  let actual = try? Data(contentsOf: copy), expected == actual else { return false }
            files += 1
        }
        return files > 0
    }
}
