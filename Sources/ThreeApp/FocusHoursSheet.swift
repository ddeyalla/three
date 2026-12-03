import SwiftUI
import ThreeCore

struct HoursEditor: Identifiable {
    let id = UUID()
    /// nil adds new hours.
    let group: FocusHoursGroup?
}

struct FocusHoursSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let editor: HoursEditor
    @State private var days: Set<Weekday>
    @State private var from: Date
    @State private var to: Date
    @State private var error: String?

    init(editor: HoursEditor) {
        self.editor = editor
        let g = editor.group
        _days = State(initialValue: Set(g?.days ?? [.monday, .tuesday, .wednesday, .thursday, .friday]))
        _from = State(initialValue: (g?.start ?? ClockTime(minutes: 600)!).date)
        _to = State(initialValue: (g?.end ?? ClockTime(minutes: 780)!).date)
    }

    private var start: ClockTime { ClockTime(from) }
    private var end: ClockTime { ClockTime.windowEnd(to) }

    /// What stops Add, said where the person looks, never as a red error.
    private var problem: String? {
        if days.isEmpty { return "Pick at least one day." }
        if start == end { return "Start and end need to be different." }
        let others = model.blocking.status.windows.filter { !(editor.group?.ids.contains($0.id) ?? false) }
        if days.allSatisfy({ d in others.contains { $0.weekday == d && $0.start == start && $0.end == end } }) {
            return "These hours are already set."
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.lg) {
            Text(editor.group == nil ? "Add focus hours" : "Edit focus hours")
                .font(Typo.heading)
            Grid(alignment: .leading, horizontalSpacing: Space.md, verticalSpacing: Space.md) {
                GridRow {
                    Text("Days").foregroundStyle(.secondary)
                    HStack(spacing: Space.xs) {
                        ForEach(Weekday.localOrder, id: \.self) { day in
                            Toggle(day.veryShort, isOn: Binding(
                                get: { days.contains(day) },
                                set: { on in if on { days.insert(day) } else { days.remove(day) } }))
                                .toggleStyle(.button)
                                .accessibilityLabel(day.full)
                        }
                    }
                }
                GridRow {
                    Text("From").foregroundStyle(.secondary)
                    DatePicker("From", selection: $from, displayedComponents: .hourAndMinute).labelsHidden()
                }
                // The label sits on the picker's line, not halfway down to the caption under it.
                GridRow(alignment: .firstTextBaseline) {
                    Text("To").foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: Space.xs) {
                        DatePicker("To", selection: $to, displayedComponents: .hourAndMinute).labelsHidden()
                        if end < start || end.minutes == 1440 {
                            Text("Ends the next day at \(end.formatted)")
                                .font(Typo.meta)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            if let message = error ?? problem {
                // A hint before anything failed reads secondary; the icon shows only with an error.
                ProblemRow(message, isProblem: error != nil)
                    .foregroundStyle(error == nil ? .secondary : .primary)
            }
            HStack(spacing: Space.sm) {
                if let group = editor.group {
                    Button("Remove") { attempt { try $0.removeFocusWindows(group.ids) } }
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(editor.group == nil ? "Add" : "Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(problem != nil)
            }
        }
        .font(Typo.body)
        .padding(Space.xl)
        .frame(width: 420)
        .onChange(of: days) { error = nil }
        .onChange(of: from) { error = nil }
        .onChange(of: to) { error = nil }
    }

    private func save() {
        attempt { store in
            let hours = try FocusHours(days: days, start: start, end: end)
            if let group = editor.group {
                try store.replaceFocusWindows(group.ids, with: hours)
            } else {
                try store.addFocusHours(hours)
            }
        }
    }

    private func attempt(_ write: (Store) throws -> Void) {
        do {
            try model.blocker.change(write)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
