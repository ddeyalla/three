import AppKit
import SwiftUI
import ThreeCore
import UniformTypeIdentifiers

/// Settings → Blocking, built for the common case: one list of what's blocked, Chrome as one status row, and the
/// rest (focus hours, removing the Chrome connection, the full coverage list) under Advanced. Adding is always
/// allowed; removing waits until blocking is off, and the Store refuses it anyway if blocking starts in between.
struct BlockingSettings: View {
    @Environment(AppModel.self) private var model
    @State private var site = ""
    @State private var listNote: ListNote?
    @State private var hoursNote: String?
    @State private var chromeNote: String?
    @State private var editing: HoursEditor?
    @State private var settingUpChrome = false
    @State private var confirmingRemoval = false
    @State private var showingAdvanced = false
    @FocusState private var siteFocused: Bool

    private struct ListNote: Equatable {
        var message: String
        var suggestion: BlockDomain?
        var isProblem = true
    }

    private var state: BlockingState { model.blocking }
    private var locked: Bool { state.policy.isActive }
    /// "You can remove this after 1:00 PM." while blocking is on, else nil.
    private var lockHelp: String? {
        guard locked else { return nil }
        return state.policy.until.map { "You can remove this after \(Format.until($0, now: state.now))." } ?? "You can remove this once blocking ends."
    }

    var body: some View {
        let setup = ChromeSetup.forThisApp
        let link = ChromeLink(manifest: setup.manifestStatus(), launcher: setup.launcher.path, browsers: state.status.browsers,
                              chromeRunning: !NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.Chrome").isEmpty,
                              now: state.now)
        Form {
            Section {
                LabeledContent("Blocking") {
                    Text(state.value).monospacedDigit()
                }
                Text(state.detail)
                    .font(Typo.meta)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            blocked
            chrome(link)
            advanced(link)
        }
        .formStyle(.grouped)
        .sheet(item: $editing) { FocusHoursSheet(editor: $0) }
        .sheet(isPresented: $settingUpChrome) { ChromeSetupSheet() }
        .confirmationDialog("Remove the Chrome connection?", isPresented: $confirmingRemoval) {
            Button("Remove", role: .destructive) { removeConnection(setup) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Chrome will stop blocking sites until you set it up again.")
        }
        .onAppear(perform: claimChromeSetup)
        .onChange(of: model.navigation.chromeSetupRequested) { claimChromeSetup() }
    }

    private func claimChromeSetup() {
        guard model.navigation.chromeSetupRequested else { return }
        model.navigation.chromeSetupRequested = false
        settingUpChrome = true
    }

    private var lockFooter: Text? {
        guard locked, let until = state.policy.until else { return nil }
        return Text("You can add now. Removing waits until blocking ends at \(Format.until(until, now: state.now)).")
    }

    // MARK: Blocked list

    private var siteRules: [BlockRule] { state.status.rules.filter(\.isSite) }
    private var appRules: [BlockRule] { state.status.rules.filter { !$0.isSite } }

    /// Every rule, sites then apps. A preset's domains (reddit.com and redd.it) share one row named for the preset;
    /// a rule that's off keeps its own row so its state stays visible.
    private var items: [BlockedItem] {
        var items: [BlockedItem] = []
        for rule in siteRules {
            guard case .domain(let d) = rule.target else { continue }
            if !rule.enabled {
                items.append(BlockedItem(rules: [rule], title: d.rawValue, detail: "Off"))
            } else if d.label != d.rawValue {
                if let i = items.firstIndex(where: { $0.title == d.label && $0.rules.allSatisfy(\.enabled) }) {
                    items[i].rules.append(rule)
                    items[i].detail = items[i].rules.map(\.name).joined(separator: ", ")
                } else {
                    items.append(BlockedItem(rules: [rule], title: d.label, detail: d.rawValue))
                }
            } else {
                items.append(BlockedItem(rules: [rule], title: d.rawValue, detail: nil))
            }
        }
        for rule in appRules {
            items.append(BlockedItem(rules: [rule], title: rule.name, detail: appDetail(rule)))
        }
        return items
    }

    /// Presets with none of their sites on the list yet.
    private var suggested: [BlockPreset] {
        BlockPreset.allCases.filter { preset in
            !preset.domains.contains { d in siteRules.contains { $0.enabled && $0.domain?.covers(d) == true } }
        }
    }

    private var blocked: some View {
        Section {
            ForEach(items) { item in
                BlockedRow(item: item, locked: locked, lockHelp: lockHelp) { listNote = remove(item.rules).map { ListNote(message: $0) } }
            }
            HStack(spacing: Space.sm) {
                TextField("Website", text: $site, prompt: Text("Add a website, like example.com"))
                    .labelsHidden()
                    .autocorrectionDisabled()
                    .focused($siteFocused)
                    .onSubmit { addSite(site) }
                    .onChange(of: site) { _, text in if !text.isEmpty { listNote = nil } }  // clearing after an add keeps its note
                Button("Add") { addSite(site) }
                    .disabled(site.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            HStack(spacing: Space.sm) {
                Button("Add App…", action: chooseApps)
                if !suggested.isEmpty {
                    Spacer(minLength: Space.sm)
                    Text("Suggested").foregroundStyle(.secondary)
                    ForEach(suggested, id: \.self) { preset in
                        Button(preset.name) { addPreset(preset) }
                            .help("Adds \(preset.domains.map(\.rawValue).joined(separator: " and "))")
                    }
                }
            }
            if let note = listNote {
                ProblemRow(note.message, isProblem: note.isProblem) {
                    Spacer(minLength: Space.xs)
                    if let suggestion = note.suggestion {
                        Button("Block \(suggestion.rawValue)") { add(.domain(suggestion)) }
                    }
                }
            }
        } header: {
            Text("Blocked")
        } footer: {
            VStack(alignment: .leading, spacing: Space.xs) {
                Text("A website includes its subdomains. Apps are hidden, never quit, while Three is open.")
                lockFooter
            }
            .foregroundStyle(.secondary)
        }
    }

    private func appDetail(_ rule: BlockRule) -> String? {
        guard let id = rule.bundleID else { return nil }
        if !rule.enabled { return "Off" }
        if InstalledApp(id) == nil { return "Not installed" }
        if id.rawValue.lowercased().hasPrefix("com.google.chrome") { return "Hides all of Chrome during focus, including Three's block page" }
        return nil
    }

    private func addPreset(_ preset: BlockPreset) {
        do {
            try model.blocker.change { try $0.addBlockPreset(preset) }
            listNote = nil
        } catch {
            listNote = ListNote(message: error.localizedDescription)
        }
    }

    private func addSite(_ text: String) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        do {
            add(try BlockTarget(classifying: text) { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil })
        } catch BlockError.invalidDomain(.pathRule(let suggestion)) {
            listNote = ListNote(message: "Blocking part of a site comes later.", suggestion: suggestion)
        } catch {
            listNote = ListNote(message: error.localizedDescription)
        }
    }

    /// The Store says, from inside the same write, whether the site was already blocked by this or a broader rule.
    /// Typed bundle identifiers and .app paths arrive here as apps, by the same rule as `three block add`.
    private func add(_ target: BlockTarget) {
        do {
            guard let addition = try model.blocker.change({ try $0.addBlockRulesReportingOutcome([target]) }).first else { return }
            let rule = addition.rule
            if addition.wasAlreadyBlocked {
                listNote = ListNote(message: rule.target == target
                                    ? "\(target.value) is already on your list."
                                    : "\(target.value) is already covered by \(rule.target.value).", isProblem: false)
            } else {
                site = ""
                // A typed bundle identifier lands under apps; say so, since the field reads as websites.
                listNote = if case .app = target { ListNote(message: "Blocked app \(rule.name).", isProblem: false) } else { nil }
                siteFocused = true
            }
        } catch {
            listNote = ListNote(message: error.localizedDescription)
        }
    }

    private func chooseApps() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = "Block"
        panel.message = "Choose apps to hide during focus."
        guard panel.runModal() == .OK else { return }
        var notes: [String] = []
        // One transaction per app, so one refusal doesn't undo the others; one re-read after them all.
        model.blocker.change { store in for url in panel.urls {
            let name = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
            guard let id = Bundle(url: url)?.bundleIdentifier else {
                notes.append("\(name) can't be blocked.")
                continue
            }
            guard id != Bundle.main.bundleIdentifier else {
                notes.append("Three can't block itself.")
                continue
            }
            do {
                let addition = try store.addBlockRulesReportingOutcome([.app(AppBundleID(parsing: id))]).first
                if addition?.wasAlreadyBlocked == true { notes.append("\(name) is already on your list.") }
            } catch BlockError.protectedApp {
                notes.append(id.lowercased().hasPrefix("com.deyalla.three") ? "Three can't block itself." : "Three can't block \(name). Your Mac needs it.")
            } catch {
                notes.append(error.localizedDescription)
            }
        } }
        listNote = notes.isEmpty ? nil : ListNote(message: notes.joined(separator: " "))
    }

    /// Removes each rule in turn and stops at the Store's first refusal (blocking started since the button was drawn).
    private func remove(_ rules: [BlockRule]) -> String? {
        do {
            try model.blocker.change { store in for rule in rules { try store.removeBlockRule(rule.id) } }
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    // MARK: Chrome

    /// One row: where Chrome stands, and the single thing to do about it when it can't block yet.
    private func chrome(_ link: ChromeLink) -> some View {
        Section {
            LabeledContent("Chrome") {
                HStack(spacing: Space.sm) {
                    Text(link.value).foregroundStyle(.secondary)
                    if link.action == .setUp {
                        Button("Set Up…") { settingUpChrome = true }
                    }
                }
            }
            if let detail = link.detail {
                Text(detail)
                    .font(Typo.meta)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } footer: {
            Text("Websites are blocked in Chrome only. To hide Safari or another browser during focus, add it as an app.")
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Advanced

    /// A row that opens the rare settings as ordinary sections below it.
    @ViewBuilder private func advanced(_ link: ChromeLink) -> some View {
        Section {
            Button { showingAdvanced.toggle() } label: {
                HStack(spacing: Space.sm) {
                    Image(systemName: "chevron.right")
                        .rotationEffect(.degrees(showingAdvanced ? 90 : 0))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text("Advanced")
                    Spacer(minLength: Space.sm)
                    if !showingAdvanced, !state.status.windows.isEmpty {
                        Text("Focus hours set").foregroundStyle(.secondary)
                    }
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityValue(showingAdvanced ? "Expanded" : "Collapsed")
        }
        if showingAdvanced {
            hours
            Section {
                if link.action == .remove {
                    LabeledContent("Chrome connection") {
                        Button("Remove…") { confirmingRemoval = true }
                            .disabled(locked)
                            .help(lockHelp ?? "Stop Chrome from asking Three what to block")
                    }
                }
                if let chromeNote { ProblemRow(chromeNote) }
                LabeledContent("Not covered") {
                    Text("Safari, Firefox and other browsers, Chrome profiles without the extension, Guest and Incognito windows, videos embedded in other sites, and apps that show web pages.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } footer: {
                Text("The extension checks addresses on your Mac. Three saves only which rule matched and when, never the address.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Focus hours

    private var hours: some View {
        Section {
            ForEach(FocusHoursGroup.groups(state.status.windows)) { group in
                HStack(spacing: Space.sm) {
                    Button { editing = HoursEditor(group: group) } label: {
                        HStack {
                            Text(FocusHoursGroup.dayLabel(group.days))
                            Spacer(minLength: Space.sm)
                            Text(group.timeLabel)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .disabled(locked)
                    .help(lockHelp ?? "Edit these hours")
                    RemoveButton(name: FocusHoursGroup.dayLabel(group.days), locked: locked, lockHelp: lockHelp) {
                        do {
                            try model.blocker.change { try $0.removeFocusWindows(group.ids) }
                            hoursNote = nil
                        } catch {
                            hoursNote = error.localizedDescription
                        }
                    }
                }
            }
            Button("Add Focus Hours…") { editing = HoursEditor(group: nil) }
            if let hoursNote { ProblemRow(hoursNote) }
        } header: {
            Text("Focus hours")
        } footer: {
            Text("Blocking also stays on at these times, between sessions and during breaks. Times follow your Mac's time zone.")
                .foregroundStyle(.secondary)
        }
    }

    private func removeConnection(_ setup: ChromeSetup) {
        do {
            try model.blocker.change { try $0.removeChromeConnection(setup) }
            chromeNote = nil
        } catch {
            chromeNote = error.localizedDescription
            showingAdvanced = true
        }
    }
}

/// One row of the blocked list: a single rule, or a preset's sites together.
private struct BlockedItem: Identifiable {
    var rules: [BlockRule]
    var title: String
    var detail: String?
    var id: String { rules.map(\.id).joined(separator: "+") }
}

private struct BlockedRow: View {
    let item: BlockedItem
    let locked: Bool
    let lockHelp: String?
    let remove: () -> Void

    var body: some View {
        HStack(spacing: Space.sm) {
            icon
                .frame(width: 16, height: 16)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Space.hairline) {
                Text(item.title)
                    .lineLimit(1)
                if let detail = item.detail {
                    Text(detail)
                        .font(Typo.meta)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .help(item.rules.first?.bundleID?.rawValue ?? "")
            Spacer(minLength: Space.sm)
            RemoveButton(name: item.title, locked: locked, lockHelp: lockHelp, action: remove)
        }
    }

    @ViewBuilder private var icon: some View {
        if let id = item.rules.first?.bundleID {
            if let app = InstalledApp(id) {
                Image(nsImage: app.icon).resizable().scaledToFit()
            } else {
                Image(systemName: "app.dashed").foregroundStyle(.secondary)
            }
        } else {
            Image(systemName: "globe").foregroundStyle(.secondary)
        }
    }
}

private struct RemoveButton: View {
    let name: String
    let locked: Bool
    let lockHelp: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "minus.circle")
        }
        .buttonStyle(.borderless)
        .disabled(locked)
        .help(lockHelp ?? "Remove \(name)")
        .accessibilityLabel("Remove \(name)")
    }
}
