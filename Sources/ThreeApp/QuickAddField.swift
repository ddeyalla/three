import SwiftUI
import ThreeCore

/// Todoist-style quick add: "Call the bank #admin 15m tomorrow". Shows what it understood as you type.
struct QuickAddField: View {
    @Environment(AppModel.self) private var model
    let defaultDay: DayKey?
    var placeholder = "Add a task"
    var claimsKeyboardShortcut = true
    @State private var text = ""
    @State private var categoryChoice: (id: String, inlineCategory: String?)?
    @FocusState private var focused: Bool

    private var parsed: QuickAdd {
        QuickAdd.parse(text, categories: model.liveCategories.map(\.name), today: model.snapshot.day)
    }

    private var category: ThreeCore.Category? {
        if let choice = categoryChoice, choice.inlineCategory == parsed.category,
           let chosen = model.liveCategories.first(where: { $0.id == choice.id }) { return chosen }
        return model.liveCategories.first { $0.name == parsed.category } ?? model.liveCategories.first
    }

    /// What it understood sits on its own line under the field, so a narrow pane never squeezes what you type.
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Space.md) {
                Image(systemName: "plus")
                    .font(Typo.body)
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
                TextField(placeholder, text: $text)
                    .textFieldStyle(.plain)
                    .focused($focused)
                    .onSubmit(submit)
                    .help("#category, @tag, a duration like 45m, and today, tomorrow, a weekday, inbox or someday")
            }
            .frame(height: 36)
            HStack(spacing: Space.sm) {
                CategoryPicker(categories: model.liveCategories, selection: category) { category in
                    categoryChoice = (category.id, parsed.category)
                    focused = true
                }
                .accessibilityIdentifier("quick-add-category")
                Spacer(minLength: 0)
                Text("\(parsed.minutes ?? model.snapshot.preferences.defaultBlockMinutes)m · \(whenLabel)")
                    .font(Typo.meta)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .monospacedDigit()
                Button(action: submit) {
                    Image(systemName: "arrow.turn.down.left")
                        .font(Typo.meta)
                        .frame(width: 28, height: 26)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .disabled(parsed.title.isEmpty)
                .help("Add task (Return)")
                .accessibilityLabel("Add task")
            }
            .padding(.bottom, Space.sm)
            if !parsed.tags.isEmpty || (!text.isEmpty && parsed.title.isEmpty) {
                preview.padding(.bottom, Space.sm)
            }
        }
        .font(Typo.body)
        .padding(.horizontal, Space.md)
        .glassEffect(.regular.tint(.white.opacity(focused ? 0.06 : 0)).interactive(), in: .rect(cornerRadius: Radius.card))
        .focusedValue(\.todayFocus, .entry)
        .onChange(of: model.navigation.quickAddRequest) { claimQuickAdd() }
        .onAppear { claimQuickAdd() }
    }

    private func submit() {
        if model.capture(text, defaultDay: defaultDay, categoryID: category?.id) {
            text = ""
            categoryChoice = nil
            focused = true
        }
    }

    /// ⌘N may switch views first, so a field that appears afterwards still takes the request.
    private func claimQuickAdd() {
        guard claimsKeyboardShortcut, model.navigation.quickAddPending else { return }
        model.navigation.quickAddPending = false
        DispatchQueue.main.async { focused = true }
    }

    private var preview: some View {
        return HStack(spacing: Space.sm) {
            if parsed.title.isEmpty {
                Text("No title yet").foregroundStyle(Theme.overrun)
            }
            ForEach(parsed.tags, id: \.self) { Text("@\($0)") }
            Spacer(minLength: 0)
        }
        .lineLimit(1)
        .font(Typo.meta)
        .foregroundStyle(.secondary)
        .monospacedDigit()
    }

    private var whenLabel: String {
        switch parsed.when {
        case .day(let d)?: Format.dayName(d, today: model.snapshot.day)
        case .inbox?: "Inbox"
        case nil: defaultDay.map { Format.dayName($0, today: model.snapshot.day) } ?? "Inbox"
        }
    }
}
