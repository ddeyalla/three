import SwiftUI
import ThreeCore

/// Today in the tasks pane: the day's summary, its tasks and a field to add one.
/// Cards drag by their title row; the order is the day's priority.
struct TodayList: View {
    @Environment(AppModel.self) private var model
    /// The card whose title row is being dragged, as its drag session reports it.
    @State private var draggingTaskId: String?
    /// The gap that card would drop into while it is over the list.
    @State private var dropGap: Int?
    @State private var cardFrames: [String: CGRect] = [:]
    private nonisolated static let space = "today-list"

    var body: some View {
        PaneList(subtitle: { TodaySummary() }) {
            let snap = model.snapshot
            if model.isTodayClosed {
                Button("Review") { model.reviewingDay = snap.day }
                    .buttonStyle(.glass)
                    .controlSize(.small)
            } else if snap.plan?.status == .draft, !snap.tasks.isEmpty {
                Button("Commit") { model.perform { try model.store.commit(day: snap.day) } }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    .help("Lock in today's plan")
            }
        } content: {
            list
        }
        .focusedSceneValue(\.todayList, true)
    }

    private var list: some View {
        let rows = model.todayRows
        return GlassEffectContainer(spacing: Space.sm) {
            VStack(alignment: .leading, spacing: Space.sm) {
                if let summary = model.snapshot.draftSummary {
                    VStack(alignment: .leading, spacing: Space.xs) {
                        Text(summary).font(Typo.body)
                        Text("Review each task. Edit its title or block, drag to reorder, or drop it from the menu. Commit when ready. Starting focus also commits this draft.")
                            .font(Typo.meta)
                            .foregroundStyle(.secondary)
                    }
                    .textSelection(.enabled)
                    .padding(.bottom, Space.sm)
                }
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                    TodayTaskCard(row: row, index: index, count: rows.count, dragging: $draggingTaskId)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.space)) } action: {
                            cardFrames[row.id] = $0
                        }
                }
                if !model.isTodayClosed, model.snapshot.activeTaskCount < Rules.maxTasks {
                    QuickAddField(defaultDay: model.snapshot.day,
                                  placeholder: rows.isEmpty ? "Add your first task" : "Add a task")
                }
                if model.snapshot.activeTaskCount > Rules.idealTasks {
                    Text(model.snapshot.activeTaskCount == Rules.maxTasks
                         ? "Five is the limit. Move one to the inbox to add another."
                         : "Three is the sweet spot. Are all of these today?")
                        .font(Typo.meta)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, Space.xs)
                        .padding(.top, Space.xs)
                }
                if !model.carryover.isEmpty { CarryoverReview() }
            }
            .coordinateSpace(.named(Self.space))
            .overlay(alignment: .topLeading) { insertionMark(rows.map(\.id)) }
            // Present only while a Today card is in flight: a drop target here at any other time
            // would hide the Tasks pane's own drop target from pane drags.
            .overlay { if draggingTaskId != nil { dropZone } }
        }
        .onChange(of: rows.map(\.id)) { _, ids in
            cardFrames = cardFrames.filter { ids.contains($0.key) }
            if let id = draggingTaskId, !ids.contains(id) {
                draggingTaskId = nil
                dropGap = nil
            }
        }
    }

    private func gap(at y: CGFloat) -> Int {
        TodayOrder.gap(at: y, ids: model.todayRows.map(\.id), frames: cardFrames)
    }

    /// Covers the cards, quick add and the note, above any text field, so a card can't drop into one.
    private var dropZone: some View {
        Color.clear
            .contentShape(.rect)
            .dropDestination(for: TodayTaskDrag.self) { items, session in
                defer { dropGap = nil }
                guard items.count == 1, let id = items.first?.taskId else { return }
                model.moveTodayTask(id, toGap: gap(at: session.location.y))
            }
            .dropConfiguration { _ in DropConfiguration(operation: .move) }
            .onDropSessionUpdated { session in
                switch session.phase {
                case .entering, .active: dropGap = gap(at: session.location.y)
                default: dropGap = nil
                }
            }
            .allowsHitTesting(false)
    }

    /// A neutral line in the gap the card would land in, shown only where the order would change.
    @ViewBuilder private func insertionMark(_ ids: [String]) -> some View {
        let frames = ids.compactMap { cardFrames[$0] }
        if let id = draggingTaskId, let gap = dropGap, frames.count == ids.count, let first = frames.first,
           TodayOrder.destination(of: id, gap: gap, in: ids) != nil {
            let y = gap == 0 ? first.minY - Space.xs
                : gap >= frames.count ? frames[frames.count - 1].maxY + Space.xs
                : (frames[gap - 1].maxY + frames[gap].minY) / 2
            Capsule()
                .fill(.primary.opacity(0.5))
                .frame(width: first.width - 2 * Space.md, height: 2)
                .offset(x: first.minX + Space.md, y: y - 1)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

private struct TodaySummary: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let date = model.snapshot.day.startDate.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
        Text(([date] + model.dayProgress).joined(separator: " · "))
    }
}

private struct TodayTaskCard: View {
    @Environment(AppModel.self) private var model
    let row: TaskRow
    let index: Int
    let count: Int
    let dragging: Binding<String?>
    @State private var editing = false

    private var isRunning: Bool { model.running?.taskId == row.id }
    private var isSelected: Bool { model.running == nil && model.selectedTask?.id == row.id }

    var body: some View {
        TaskCard(row: row, running: isRunning, selected: isSelected,
                 expanded: isRunning || isSelected || model.navigation.expandedTaskId == row.id,
                 onTap: {
                     if model.isTodayClosed { model.reviewingDay = model.snapshot.day }
                     else if row.task.status.isOpen && model.running == nil { model.select(row) }
                     else { model.navigation.toggleExpanded(row) }
                 },
                 reorder: model.isTodayClosed ? nil : CardReorder(dragging: dragging,
                                      moveUp: index > 0 ? { model.moveTodayTask(row.id, by: -1) } : nil,
                                      moveDown: index < count - 1 ? { model.moveTodayTask(row.id, by: 1) } : nil),
                 canRename: !model.isTodayClosed) {
            TaskDurationLabel(row: row)
        } actions: {
            TaskMenuItems(row: row, customBlock: model.isTodayClosed ? nil : { editing = true })
            Divider()
            Button("Move Up") { model.moveTodayTask(row.id, by: -1) }.disabled(model.isTodayClosed || index == 0)
            Button("Move Down") { model.moveTodayTask(row.id, by: 1) }.disabled(model.isTodayClosed || index == count - 1)
        }
        .sheet(isPresented: $editing) { TaskEditor(row: row) }
        .focusedValue(\.todayFocus, .card(row.id))
    }
}

private struct TaskDurationLabel: View {
    @Environment(AppModel.self) private var model
    let row: TaskRow

    var body: some View {
        switch row.task.status {
        case .carried:
            Label("Tomorrow", systemImage: "arrow.turn.up.right")
        case .done:
            Text(Format.duration(row.focusedSeconds))
        default:
            let focused = model.snapshot.focusedSeconds(of: row, at: model.now)
            if focused >= 60 {
                Text("\(Int(focused / 60)) / \(row.task.blockMinutes)m")
            } else {
                Text("\(row.task.blockMinutes)m")
            }
        }
    }
}

private struct CarryoverReview: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            Text("Unfinished from earlier days").font(Typo.heading)
            Text("Accept adds a copy to today or a later day and keeps the earlier record. Dismiss drops the earlier task. Nothing moves until you choose.")
                .font(Typo.meta)
                .foregroundStyle(.secondary)
            ForEach(model.carryover) { row in
                VStack(alignment: .leading, spacing: Space.xs) {
                    Text(row.task.title).font(Typo.body)
                    TaskDetailLine(row: row)
                    HStack {
                        Text("\(row.task.blockMinutes)m").foregroundStyle(.secondary)
                        Spacer()
                        Button("Dismiss") { model.perform { _ = try model.store.dismissCarry(row.id) } }
                            .help("Drop \(row.task.title) on its original day")
                        Menu("Accept on") {
                            let today = model.snapshot.day
                            ForEach(1..<7, id: \.self) { offset in
                                let day = today.adding(days: offset)
                                Button(Format.dayName(day, today: today)) { model.schedule(row, on: day) }
                            }
                        }
                        .fixedSize()
                        .disabled(model.running?.taskId == row.id)
                        .help("Add a copy of \(row.task.title) to a later day")
                        Button("Accept today") { model.perform { try model.store.carry(row.id, to: .day(model.snapshot.day)) } }
                            .disabled(model.snapshot.activeTaskCount >= Rules.maxTasks || model.running?.taskId == row.id)
                    }
                    .font(Typo.body)
                }
                .padding(Space.sm)
                .glassEffect(.regular, in: .rect(cornerRadius: Radius.card))
            }
        }
        .padding(.top, Space.md)
    }
}
