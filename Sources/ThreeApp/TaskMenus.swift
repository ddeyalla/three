import SwiftUI
import ThreeCore

/// Today, Tomorrow, the rest of the week, or back to the inbox.
struct ScheduleMenuItems: View {
    @Environment(AppModel.self) private var model
    let row: TaskRow

    var body: some View {
        let today = model.snapshot.day
        ForEach(0..<7, id: \.self) { offset in
            let day = today.adding(days: offset)
            Button(Format.dayName(day, today: today)) { model.schedule(row, on: day) }
                .disabled(model.day(of: row.id) == day)
        }
        Divider()
        Button("Inbox") { model.schedule(row, on: nil) }
            .disabled(model.day(of: row.id) == nil && model.inbox.contains { $0.id == row.id })
    }
}

/// Edit menu items shared by every task card.
struct TaskMenuItems: View {
    @Environment(AppModel.self) private var model
    let row: TaskRow
    /// Opens the editor for a block length the presets don't cover.
    var customBlock: (() -> Void)?

    var body: some View {
        if model.isTodayClosed, model.day(of: row.id) == model.snapshot.day {
            Button("Review closed day") { model.reviewingDay = model.snapshot.day }
        } else if row.task.status.isOpen, model.day(of: row.id) == model.snapshot.day {
            Button("Start now") { model.start(row) }.disabled(model.running?.kind == .focus)
        }
        if row.task.status.isOpen || row.task.status == .dropped {
            Menu("Schedule") { ScheduleMenuItems(row: row) }
        }
        Menu("Block") {
            ForEach([15, 25, 30, 45, 60, 90, 120, 180, 240], id: \.self) { m in
                Button(Format.duration(TimeInterval(m * 60))) { model.perform { try model.store.updateTask(row.id, blockMinutes: m) } }
            }
            if let customBlock {
                Divider()
                Button("Custom…", action: customBlock)
            }
        }
        Menu("Category") {
            ForEach(model.liveCategories) { c in
                Button(c.name) { model.perform { try model.store.updateTask(row.id, category: c.id) } }
            }
        }
        Button(row.task.strict ? "Strict (one-way)" : "Make strict (one-way)") {
            model.perform { try model.store.setTaskStrict(row.id) }
        }
        .disabled(row.task.strict)
        .help("Prevents new unblock requests during this task's focus sessions. This cannot be undone. Existing unblocks last until they expire.")
        .accessibilityHint("Prevents new unblock requests. This cannot be undone. Existing unblocks last until they expire.")
        if !model.liveTags.isEmpty || !row.tags.isEmpty {
            Menu("Tags") {
                ForEach(Array(Set(model.liveTags + row.tags)).sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }) { tag in
                    let on = row.tags.contains { $0.id == tag.id }
                    Toggle("@\(tag.name)", isOn: Binding(get: { on }, set: { add in
                        model.perform { add ? try model.store.addTags([tag.name], to: row.id) : try model.store.removeTag(tag.id, from: row.id) }
                    }))
                }
            }
        }
        Divider()
        if row.task.status.isOpen {
            Button("Drop task") { model.perform { try model.store.setTaskStatus(row.id, .dropped) } }
        }
        Button("Delete", role: .destructive) { model.perform { try model.store.removeTask(row.id) } }
    }
}

/// The title and an exact block length, opened from Block → Custom… in a card's menu.
struct TaskEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let row: TaskRow
    @State private var title: String
    @State private var minutes: Int

    init(row: TaskRow) {
        self.row = row
        _title = State(initialValue: row.task.title)
        _minutes = State(initialValue: row.task.blockMinutes)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.md) {
            Text("Task details").font(Typo.heading)
            TextField("Title", text: $title).textFieldStyle(.roundedBorder)
            Stepper("Block · \(minutes) min", value: $minutes, in: 5...480, step: 5)
            ErrorNote()
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Save") {
                    if model.perform({ try model.store.updateTask(row.id, title: title, blockMinutes: minutes) }) { dismiss() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .font(Typo.body)
        .padding(Space.xl)
        .frame(width: 360)
    }
}

/// Notes in place, saved shortly after you stop typing.
struct NotesField: View {
    @Environment(AppModel.self) private var model
    let row: TaskRow
    @State private var text = ""
    /// Typing not saved yet, for the task it was typed into.
    @State private var pending: (id: String, notes: String)?
    @State private var save: Task<Void, Never>?

    var body: some View {
        TextField("Notes", text: $text, axis: .vertical)
            .textFieldStyle(.plain)
            .font(Typo.body)
            .foregroundStyle(.secondary)
            .lineLimit(1...8)
            .onAppear { text = row.task.notes }
            .onChange(of: row.id) { flush(); text = row.task.notes }
            .onChange(of: text) {
                save?.cancel()
                guard text != row.task.notes else { pending = nil; return }
                pending = (row.id, text)
                save = Task {
                    try? await Task.sleep(for: .milliseconds(600))
                    guard !Task.isCancelled else { return }
                    flush()
                }
            }
            .onDisappear(perform: flush)
    }

    /// Saves pending typing now, so closing the card or switching tasks keeps it. A task removed while the save
    /// waited has nothing left to save to, which is not an error.
    private func flush() {
        save?.cancel()
        save = nil
        guard let pending else { return }
        self.pending = nil
        model.perform {
            do { try model.store.updateTask(pending.id, notes: pending.notes) } catch ThreeError.noSuchTask(_) {}
        }
    }
}
