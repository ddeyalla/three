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
