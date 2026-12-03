import Observation
import ThreeCore

/// Where the window is: the list on screen, the card or tag opened in place, the Review sheet, the Settings tab, and
/// the one-shot requests other surfaces leave for a view to claim. It reads and writes nothing in the Store.
@MainActor
@Observable
final class NavigationState {
    var destination: Destination = .today
    /// The card opened in place in Inbox, Upcoming or Done, or the tag opened in Tags.
    var expandedTaskId: String?
    /// Bumped by `requestQuickAdd` when the list on screen stays; its field claims the pending request.
    /// A list that appears instead claims `quickAddPending` on appear.
    var quickAddRequest = 0
    var quickAddPending = false
    /// The day shown in the Review sheet's Day section. Setting a day opens the sheet there;
    /// nil shows the most recent closed day.
    var reviewingDay: DayKey? {
        didSet { if reviewingDay != nil { reviewSection = .day } }
    }
    /// The Review sheet (Day · History · Trends) is open on this section; nil when closed.
    var reviewSection: ReviewSection?
    var reviewingRecovery = false
    /// The Settings tab to show, so Blocking Settings… can open it there.
    var settingsTab: SettingsTab = .timer
    /// Set by the menu bar's Set Up Chrome…; the Blocking tab claims it and opens the setup sheet.
    var chromeSetupRequested = false

    /// THREE_OPEN=inbox|upcoming|done|tags opens on that view, and day|history|trends opens
    /// the Review sheet there, for screenshots and scripts. Anything else stays on Today.
    init(open: String? = nil) {
        guard let open else { return }
        if let d = Destination(rawValue: open) { destination = d }
        reviewSection = ReviewSection(rawValue: open)
    }

    /// Opens the Review sheet on a section. The Day section starts on the most recent closed day.
    func openReview(_ section: ReviewSection) {
        reviewSection = section
    }

    func closeReview() {
        reviewSection = nil
        reviewingDay = nil
    }

    func reviewRecovery() {
        closeReview()
        reviewingRecovery = true
    }

    func toggleExpanded(_ row: TaskRow) {
        expandedTaskId = expandedTaskId == row.id ? nil : row.id
    }

    /// Puts the cursor in quick add on `preferred`, or in the Inbox when that list can't take another task.
    /// Switching lists leaves the claim to the field that appears, so the outgoing list's field can't take it.
    func requestQuickAdd(on preferred: Destination?, todayIsFull: Bool) {
        let shown = destination
        if let preferred { destination = preferred }
        if ![.today, .inbox, .upcoming].contains(destination) || (destination == .today && todayIsFull) {
            destination = .inbox
        }
        quickAddPending = true
        if destination == shown { quickAddRequest += 1 }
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
