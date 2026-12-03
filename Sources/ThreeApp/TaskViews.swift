import SwiftUI
import ThreeCore

/// One task as a glass card. The top row is the completion circle, the title and what trails it (duration, then
/// the ellipsis menu); the row under it holds category, tags and step count, aligned with the title. Open, it adds
/// steps, tags and notes.
struct TaskCard<Trailing: View, Actions: View>: View {
    @Environment(AppModel.self) private var model
    let row: TaskRow
    var running = false
    var selected = false
    /// Shows steps and notes in place.
    var expanded = false
    /// Runs when the card's header is clicked anywhere but the title, the buttons and the pickers in it.
    var onTap: () -> Void = {}
    /// Set on an ordered list: the header becomes a drag handle and VoiceOver gets the moves.
    var reorder: CardReorder?
    /// Clicking the title, or Rename in the menus, turns the title into a field.
    var canRename = true
    /// The ellipsis menu at the end of the top row. The same items are always on the context menu.
    var showsMenuButton = true
    @ViewBuilder var trailing: Trailing
    @ViewBuilder var actions: Actions

    @State private var renaming = false
    @State private var draft = ""
    @State private var hoveringTitle = false
    @FocusState private var titleFocused: Bool

    private var isClosed: Bool { !row.task.status.isOpen }
    private var isTravelling: Bool { reorder?.dragging.wrappedValue == row.id }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            VStack(alignment: .leading, spacing: Space.xs) {
                HStack(spacing: Space.md) {
                    CompletionButton(row: row)
                    title
                    Spacer(minLength: 0)
                    HStack(spacing: Space.sm) {
                        trailing
                            .font(Typo.body)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                        if showsMenuButton { menuButton }
                    }
                }
                TaskDetailLine(row: row, editableCategory: row.task.status != .carried)
                    .padding(.leading, Space.xl + Space.md)
            }
            .contentShape(.rect)
            // Clicking the card around the field saves, since glass and text don't take focus from it.
            .onTapGesture { renaming ? commitRename() : onTap() }
            .modifier(CardDragSource(row: row, reorder: reorder) { dragPreview })
            if let reference = row.task.linearRef {
                Group {
                    if let issue = LinearIssueLink(reference) {
                        Link(destination: issue.url) { Label(issue.title, systemImage: "arrow.up.right") }
                            .help(issue.url.absoluteString)
                    } else {
                        Text(reference).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                .font(Typo.meta)
                .padding(.leading, Space.xl + Space.md)
            }
            if expanded {
                VStack(alignment: .leading, spacing: Space.sm) {
                    StepList(row: row)
                    TagAdder(row: row)
                    NotesField(row: row)
                }
                .padding(.leading, Space.xl + Space.md)
                .padding(.bottom, Space.xs)
            }
        }
        // Inside the glass: a GlassEffectContainer ignores opacity applied to the card from outside.
        .opacity(isTravelling ? 0.5 : isClosed ? 0.7 : 1)
        .padding(.horizontal, Space.md)
        .padding(.vertical, Space.sm)
        .contentShape(.rect(cornerRadius: Radius.card))
        .glassEffect(glass, in: .rect(cornerRadius: Radius.card))
        .contextMenu { menuItems }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(selected || running ? .isSelected : [])
    }

    /// The title as text, or as a field while renaming. Both sit on the same inset so nothing shifts between them;
    /// the negative leading padding keeps the glyphs aligned with the row underneath.
    @ViewBuilder private var title: some View {
        Group {
            if renaming {
                TextField("Title", text: $draft)
                    .textFieldStyle(.plain)
                    .focused($titleFocused)
                    // After the click or menu that started it settles; claimed at once, focus can bounce back.
                    .onAppear { DispatchQueue.main.async { titleFocused = true } }
                    .onSubmit(commitRename)
                    .onExitCommand { renaming = false }
                    .onChange(of: titleFocused) { if !titleFocused && renaming { commitRename() } }
                    // Switching lists mid-edit keeps what was typed.
                    .onDisappear(perform: commitRename)
                    .focusedValue(\.todayFocus, .entry)
                    .accessibilityLabel("Task title")
            } else {
                Text(row.task.title)
                    .foregroundStyle(isClosed ? .secondary : .primary)
                    .lineLimit(1)
            }
        }
        .font(Typo.body)
        .padding(.horizontal, Space.xs)
        .padding(.vertical, Space.hairline)
        .frame(maxWidth: renaming ? .infinity : nil, alignment: .leading)
        .background(titleFill, in: .rect(cornerRadius: Radius.block))
        .padding(.leading, -Space.xs)
        .contentShape(.rect)
        .onHover { hoveringTitle = $0 }
        .pointerStyle(canRename && !renaming ? .horizontalText : nil)
        // Off while renaming, so clicks inside the field place the cursor instead of starting over.
        .gesture(TapGesture().onEnded { canRename ? beginRename() : onTap() }, including: renaming ? .subviews : .all)
        .help(renaming ? "" : row.task.title)
        .accessibilityAddTraits(renaming ? [] : .isButton)
        .accessibilityValue(renaming ? "" : expanded ? "Details expanded" : "Details collapsed")
        .accessibilityAction(named: expanded ? "Collapse" : "Expand", onTap)
        .accessibilityActions {
            if canRename { Button("Rename", action: beginRename) }
            if let up = reorder?.moveUp { Button("Move Up", action: up) }
            if let down = reorder?.moveDown { Button("Move Down", action: down) }
        }
    }

    /// Instant, no animation: the title is hovered constantly.
    private var titleFill: Color {
        if renaming { return Theme.rowFill }
        return hoveringTitle && canRename ? Theme.rowHover : .clear
    }

    private var menuButton: some View {
        Menu { menuItems } label: {
            Image(systemName: "ellipsis")
                .font(Typo.body)
                .foregroundStyle(.secondary)
                .frame(width: Space.xl, height: Space.xl)
                .contentShape(.rect)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More")
        .accessibilityLabel("Actions for \(row.task.title)")
    }

    @ViewBuilder private var menuItems: some View {
        Button("Rename", action: beginRename).disabled(!canRename)
        actions
    }

    private func beginRename() {
        guard canRename else { return }
        draft = row.task.title
        renaming = true
    }

    /// Return or clicking away saves; an empty or unchanged title leaves the task as it was.
    private func commitRename() {
        guard renaming else { return }
        renaming = false
        let title = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title != row.task.title else { return }
        model.perform { try model.store.updateTask(row.id, title: title) }
    }

    /// The collapsed title row, even when the card is open.
    private var dragPreview: some View {
        HStack(spacing: Space.md) {
            Image(systemName: row.task.status == .done ? "checkmark.circle.fill" : "circle")
                .imageScale(.large)
                .foregroundStyle(row.category.color)
            Text(row.task.title)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            trailing
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .font(Typo.body)
        .padding(.horizontal, Space.md)
        .padding(.vertical, Space.sm)
        .frame(width: 288)
        .glassEffect(.regular, in: .rect(cornerRadius: Radius.card))
    }

    private var glass: Glass {
        if running { return .regular.tint(row.category.color.opacity(0.3)).interactive() }
        if selected { return .regular.tint(.white.opacity(0.08)).interactive() }
        return .regular.interactive()
    }
}

/// What a card on an ordered list needs: where to report that it is being dragged, and its menu moves.
struct CardReorder {
    var dragging: Binding<String?>
    var moveUp: (() -> Void)?
    var moveDown: (() -> Void)?
}

/// Makes a title row the drag handle for its card. The list reads `dragging` to know a card is in flight.
private struct CardDragSource<Preview: View>: ViewModifier {
    let row: TaskRow
    let reorder: CardReorder?
    @ViewBuilder var preview: () -> Preview

    func body(content: Content) -> some View {
        if let reorder {
            content
                .draggable(TodayTaskDrag(taskId: row.id), preview: preview)
                .dragConfiguration(.init(operationsWithinApp: .init(allowCopy: false, allowMove: true),
                                         operationsOutsideApp: .init(allowCopy: false)))
                .onDragSessionUpdated { session in
                    switch session.phase {
                    case .initial, .active:
                        if reorder.dragging.wrappedValue != row.id { reorder.dragging.wrappedValue = row.id }
                    case .ended:
                        if reorder.dragging.wrappedValue == row.id { reorder.dragging.wrappedValue = nil }
                    default:
                        break
                    }
                }
        } else {
            content
        }
    }
}

/// The quiet line under a task: category, tags, step count, and whether it has notes.
struct TaskDetailLine: View {
    @Environment(AppModel.self) private var model
    let row: TaskRow
    var editableCategory = false

    /// In a narrow card the step count and notes mark give way first, then the tags.
    var body: some View {
        HStack(spacing: Space.xs) {
            if editableCategory {
                CategoryPicker(categories: model.liveCategories, selection: row.category) { category in
                    model.perform { try model.store.updateTask(row.id, category: category.id) }
                }
            } else {
                Circle().fill(row.category.color).frame(width: 6, height: 6)
                Text(row.category.name)
            }
            if row.task.strict {
                Text("Strict")
                    .fixedSize()
                    .help("No new unblock requests during this task's focus sessions. Strictness is one-way.")
                    .accessibilityLabel("Strict task. No new unblock requests. Strictness is one-way.")
            }
            ViewThatFits(in: .horizontal) {
                details(tags: true, extras: true)
                details(tags: true, extras: false)
                Color.clear.frame(width: 0, height: 0)
            }
        }
        .font(Typo.meta)
        .foregroundStyle(.secondary)
        .monospacedDigit()
        .lineLimit(1)
    }

    private func details(tags: Bool, extras: Bool) -> some View {
        HStack(spacing: Space.xs) {
            if tags { ForEach(row.tags) { Text("@\($0.name)") } }
            if extras, !row.steps.isEmpty {
                Text("·")
                Label("\(row.steps.filter(\.done).count)/\(row.steps.count)", systemImage: "checklist")
                    .labelStyle(.titleAndIcon)
            }
            if extras, !row.task.notes.isEmpty {
                Image(systemName: "text.alignleft").accessibilityLabel("Has notes")
            }
        }
        .fixedSize()
    }
}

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
    @State private var draft = ""
    @State private var adding = false
    @FocusState private var focused: Bool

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
            // A button first, so opening a card never drops a cursor into it.
            if adding {
                HStack(spacing: Space.sm) {
                    Image(systemName: "plus").foregroundStyle(.secondary).frame(width: 14)
                    TextField("Next small step", text: $draft)
                        .textFieldStyle(.plain)
                        .focused($focused)
                        // After the click that revealed it settles; claimed at once, the cursor lands in Notes.
                        .onAppear { DispatchQueue.main.async { focused = true } }
                        .onSubmit(add)
                        .onExitCommand { adding = false; draft = "" }
                }
            } else {
                Button {
                    adding = true
                } label: {
                    Label(row.steps.isEmpty ? "Break it down" : "Add a step", systemImage: "plus")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .font(Typo.body)
        .onChange(of: focused) { if !focused && draft.isEmpty { adding = false } }
    }

    private func add() {
        let title = draft
        guard !title.trimmingCharacters(in: .whitespaces).isEmpty else { adding = false; return }
        model.perform { try model.store.addStep(to: row.id, title: title) }
        if model.error == nil { draft = ""; focused = true }
    }
}

/// "Add a tag" until clicked, then a field: type one or more names, with or without "@".
struct TagAdder: View {
    @Environment(AppModel.self) private var model
    let row: TaskRow
    @State private var draft = ""
    @State private var adding = false
    @FocusState private var focused: Bool

    var body: some View {
        Group {
            if adding {
                HStack(spacing: Space.sm) {
                    Image(systemName: "number").foregroundStyle(.secondary).frame(width: 14)
                    TextField("onboarding, launch", text: $draft)
                        .textFieldStyle(.plain)
                        .focused($focused)
                        .onAppear { DispatchQueue.main.async { focused = true } }
                        .onSubmit(add)
                        .onExitCommand { adding = false; draft = "" }
                }
            } else {
                Button { adding = true } label: {
                    Label(row.tags.isEmpty ? "Add a tag" : "Add another tag", systemImage: "number")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Tags group work across days, like a product or a feature, and add up its time")
            }
        }
        .font(Typo.body)
        .onChange(of: focused) { if !focused && draft.isEmpty { adding = false } }
    }

    private func add() {
        let names = draft.split(whereSeparator: { $0 == "," || $0 == " " }).map(String.init)
        guard !names.isEmpty else { adding = false; return }
        model.perform { try model.store.addTags(names, to: row.id) }
        if model.error == nil { draft = ""; adding = false }
    }
}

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
                    .help("#category, @tag, a duration like 45m, and today, tomorrow, a weekday or inbox")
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
    @State private var save: Task<Void, Never>?

    var body: some View {
        TextField("Notes", text: $text, axis: .vertical)
            .textFieldStyle(.plain)
            .font(Typo.body)
            .foregroundStyle(.secondary)
            .lineLimit(1...8)
            .onAppear { text = row.task.notes }
            .onChange(of: row.id) { text = row.task.notes }
            .onChange(of: text) {
                save?.cancel()
                let value = text, id = row.id
                guard value != row.task.notes else { return }
                save = Task {
                    try? await Task.sleep(for: .milliseconds(600))
                    guard !Task.isCancelled else { return }
                    model.perform { try model.store.updateTask(id, notes: value) }
                }
            }
    }
}

/// The last thing that went wrong, with a way to wave it off. Shown wherever an action can fail.
struct ErrorNote: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let error = model.error {
            HStack(alignment: .firstTextBaseline, spacing: Space.sm) {
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(Theme.overrun)
                Text(error).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: Space.xs)
                Button { model.error = nil } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Dismiss")
                    .accessibilityLabel("Dismiss error")
            }
            .font(Typo.body)
        }
    }
}
