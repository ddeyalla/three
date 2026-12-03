import SwiftUI
import ThreeCore

/// Pick one, as a row of glass capsules each sized to its label. The chosen one lightens and its text turns primary;
/// none of them is a prominent button. Used for the reflection panel's answers and for switching the tasks pane.
struct ChoiceCapsules<Value: Hashable>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    struct Option: Identifiable {
        var value: Value
        var title: String
        /// Shown instead of the title, which stays as the accessibility label.
        var symbol: String?
        var id: Value { value }

        init(_ value: Value, _ title: String, symbol: String? = nil) {
            self.value = value
            self.title = title
            self.symbol = symbol
        }
    }

    @Binding var selection: Value
    let options: [Option]

    var body: some View {
        GlassEffectContainer(spacing: Space.xs) {
            HStack(spacing: Space.xs) {
                ForEach(options) { option in
                    let chosen = selection == option.value
                    Button { selection = option.value } label: {
                        Group {
                            if let symbol = option.symbol {
                                Image(systemName: symbol).accessibilityLabel(option.title)
                            } else {
                                Text(option.title)
                            }
                        }
                        .font(Typo.body)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .monospacedDigit()
                        .foregroundStyle(chosen ? .primary : .secondary)
                        .padding(.horizontal, option.symbol == nil ? Space.md : 0)
                        .frame(minWidth: 28, minHeight: 28)
                        .contentShape(.capsule)
                    }
                    .buttonStyle(.plain)
                    .glassEffect(chosen ? .regular.tint(.white.opacity(0.15)).interactive() : .regular.interactive(), in: .capsule)
                    .help(option.symbol == nil ? "" : option.title)
                    .accessibilityAddTraits(chosen ? .isSelected : [])
                }
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: selection)
    }
}

/// The one way to mark a task done, or undo it.
struct CompletionButton: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let row: TaskRow

    private var isDone: Bool { row.task.status == .done }

    var body: some View {
        Button {
            model.perform { try model.store.setTaskStatus(row.id, isDone ? .todo : .done) }
        } label: {
            Image(systemName: isDone ? "checkmark.circle.fill" : "circle")
                .font(Typo.body)
                .imageScale(.large)
                .foregroundStyle(row.task.status == .carried ? AnyShapeStyle(.tertiary) : AnyShapeStyle(row.category.color))
                .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                .frame(width: Space.xl, height: Space.xl)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(row.task.status == .carried)
        .help(isDone ? "Mark not done" : model.running?.taskId == row.id ? "Mark done and end this block" : "Mark done")
        .accessibilityLabel("\(isDone ? "Mark not done" : "Mark done"): \(row.task.title)")
    }
}

/// A task's checklist, with a field to add the next step.
struct StepList: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let row: TaskRow

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs + 2) {
            ForEach(row.steps) { step in
                Button {
                    model.perform { try model.store.toggleStep(step.id) }
                } label: {
                    HStack(spacing: Space.sm) {
                        Image(systemName: step.done ? "checkmark.square.fill" : "square")
                            .foregroundStyle(step.done ? AnyShapeStyle(row.category.color) : AnyShapeStyle(.secondary))
                            .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                        Text(step.title)
                            .foregroundStyle(step.done ? .secondary : .primary)
                            .strikethrough(step.done, color: .secondary)
                            .lineLimit(2)
                    }
                    .frame(maxWidth: .infinity, minHeight: Space.xl, alignment: .leading)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(step.title)
                .accessibilityValue(step.done ? "Done" : "Not done")
                .contextMenu {
                    Button("Delete step", role: .destructive) { model.perform { try model.store.removeStep(step.id) } }
                }
            }
            // Stays open after each step, so a task can be broken down in one go.
            InlineAddField(icon: "plus", label: row.steps.isEmpty ? "Break it down" : "Add a step",
                           placeholder: "Next small step", staysOpen: true) { draft in
                guard !draft.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
                return model.perform { try model.store.addStep(to: row.id, title: draft) }
            }
        }
        .font(Typo.body)
    }
}

/// "Add a tag" until clicked, then a field: type one or more names, with or without "@".
struct TagAdder: View {
    @Environment(AppModel.self) private var model
    let row: TaskRow

    var body: some View {
        InlineAddField(icon: "number", label: row.tags.isEmpty ? "Add a tag" : "Add another tag", placeholder: "onboarding, launch",
                       help: "Tags group work across days, like a product or a feature, and add up its time") { draft in
            let names = draft.split(whereSeparator: { $0 == "," || $0 == " " }).map(String.init)
            guard !names.isEmpty else { return nil }
            return model.perform { try model.store.addTags(names, to: row.id) }
        }
    }
}

/// A quiet button that becomes a field when clicked, so opening a card never drops a cursor into it. Return adds;
/// Esc, or leaving the field empty, puts the button back.
struct InlineAddField: View {
    let icon: String
    let label: String
    let placeholder: String
    var help: String?
    /// Keep the field open and focused after an add, for adding several in a row.
    var staysOpen = false
    /// Adds the draft: nil when there was nothing to add, else whether it worked. A failure keeps the draft.
    let add: (String) -> Bool?
    @State private var draft = ""
    @State private var adding = false
    @FocusState private var focused: Bool

    var body: some View {
        Group {
            if adding {
                HStack(spacing: Space.sm) {
                    Image(systemName: icon).foregroundStyle(.secondary).frame(width: 14)
                    TextField(placeholder, text: $draft)
                        .textFieldStyle(.plain)
                        .focused($focused)
                        // After the click that revealed it settles; claimed at once, the cursor lands in Notes.
                        .onAppear { DispatchQueue.main.async { focused = true } }
                        .onSubmit(submit)
                        .onExitCommand { adding = false; draft = "" }
                }
            } else if let help {
                button.help(help)
            } else {
                button
            }
        }
        .font(Typo.body)
        .onChange(of: focused) { if !focused && draft.isEmpty { adding = false } }
    }

    private var button: some View {
        Button { adding = true } label: {
            Label(label, systemImage: icon)
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
    }

    private func submit() {
        switch add(draft) {
        case nil: adding = false
        case true?:
            draft = ""
            if staysOpen { focused = true } else { adding = false }
        case false?: break
        }
    }
}
