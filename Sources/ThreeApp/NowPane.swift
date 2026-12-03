import SwiftUI
import ThreeCore

/// The middle pane: one column of what the dial is about, how long is left, and what to do.
struct NowPane: View {
    var body: some View {
        GeometryReader { geo in
            ScrollView {
                TimerSection(dial: DialView.diameter(fitting: geo.size))
                    .padding(Space.xl)
                    .frame(maxWidth: .infinity, minHeight: geo.size.height,
                           alignment: Alignment(horizontal: .center, vertical: .optical))
            }
        }
    }
}

private extension VerticalAlignment {
    /// Two parts of the spare height above the column and three below, so it reads as centred.
    enum Optical: AlignmentID {
        static func defaultValue(in d: ViewDimensions) -> CGFloat { d.height * 0.4 }
    }

    static let optical = VerticalAlignment(Optical.self)
}

// MARK: Timer

/// What Now shows. Every group in the column reads this instead of re-deriving it from the timer.
private enum NowState {
    /// Nothing running; Start would time this task.
    case ready(TaskRow)
    /// A focus block, running, paused or past its end. A block started without a task has none.
    case focus(Session, TaskRow?)
    case rest(Session, next: TaskRow?)
    /// Nothing open and nothing done yet.
    case empty
    /// Nothing open, and at least one task done.
    case allDone
    case closed

    @MainActor init(_ model: AppModel) {
        if let running = model.running {
            self = running.kind == .focus ? .focus(running, model.runningTask) : .rest(running, next: model.selectedTask)
        } else if model.isTodayClosed {
            self = .closed
        } else if let task = model.selectedTask {
            self = .ready(task)
        } else {
            self = model.snapshot.doneCount > 0 ? .allDone : .empty
        }
    }

    /// The task whose title, category and current step lead the column.
    var task: TaskRow? {
        switch self {
        case .ready(let task): task
        case .focus(_, let task): task
        default: nil
        }
    }

    /// Whether there is a time to read: empty and finished days show the dial as a picture only.
    var isTiming: Bool {
        switch self {
        case .empty, .allDone, .closed: false
        default: true
        }
    }

    var isPaused: Bool {
        if case .focus(let session, _) = self { return session.isPaused }
        return false
    }
}

private struct TimerSection: View {
    @Environment(AppModel.self) private var model
    let dial: CGFloat

    var body: some View {
        let state = NowState(model)
        VStack(spacing: Space.xl) {
            what(state)
            VStack(spacing: 0) {
                DialView(size: dial)
                if state.isTiming {
                    Text(readout)
                        .font(Typo.display)
                        .foregroundStyle(readoutStyle(state))
                        .contentTransition(.numericText(countsDown: true))
                        .padding(.top, Space.md)
                    status(state)
                        .font(Typo.body)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .padding(.top, Space.xs)
                }
            }
            if case .allDone = state {} else {
                Controls(state: state)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func what(_ state: NowState) -> some View {
        VStack(spacing: Space.sm) {
            VStack(spacing: Space.hairline) {
                Text(title(state))
                    .font(Typo.title)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .frame(maxWidth: 420)
                    .help(state.task?.task.title ?? "")
                    .accessibilityAddTraits(.isHeader)
                subtitle(state)
            }
            if let task = state.task, !task.steps.isEmpty {
                CurrentStep(row: task)
            }
        }
    }

    private func title(_ state: NowState) -> String {
        switch state {
        case .ready(let task): task.task.title
        case .focus(_, let task): task?.task.title ?? "Focus"
        case .rest: "Break"
        case .empty: "What are your three today?"
        case .allDone: "All done for today"
        case .closed: "Today is closed"
        }
    }

    @ViewBuilder private func subtitle(_ state: NowState) -> some View {
        switch state {
        case .ready(let task), .focus(_, let task?):
            HStack(spacing: Space.xs) {
                Circle().fill(task.category.color).frame(width: 6, height: 6)
                Text(task.category.name)
            }
            .font(Typo.meta)
            .foregroundStyle(.secondary)
            .accessibilityElement(children: .combine)
        case .rest(_, let next?):
            Text("Up next · \(next.task.title)")
                .font(Typo.meta)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        case .empty:
            Text("Add a task, then start a block.")
                .font(Typo.body)
                .foregroundStyle(.secondary)
        case .allDone, .closed:
            Text(model.dayProgress.joined(separator: " · "))
                .font(Typo.body)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        default:
            EmptyView()
        }
    }

    private var readout: String {
        Format.clock(model.remaining ?? TimeInterval(model.dialMinutes * 60))
    }

    private func readoutStyle(_ state: NowState) -> AnyShapeStyle {
        if (model.remaining ?? 1) <= 0 { return AnyShapeStyle(Theme.overrun) }
        return state.isPaused ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary)
    }

    /// One plain line under the time left: the span, Paused, or when an overrunning block was due to end.
    /// While something is really being blocked, a quiet "· Blocking" follows it.
    private func status(_ state: NowState) -> some View {
        HStack(spacing: 0) {
            timing(state)
            if model.blocking.isEnforcing {
                Text(" · \(Image(systemName: "hand.raised.fill")) Blocking")
                    .help("\(model.blocking.headline). \(model.blocking.detail)")
                    .accessibilityLabel(model.blocking.headline)
            }
        }
    }

    @ViewBuilder private func timing(_ state: NowState) -> some View {
        if state.isPaused {
            Label("Paused", systemImage: "pause.fill")
        } else if let running = model.running {
            Text(running.remaining(at: model.now) <= 0
                 ? "Ended \(Format.time(running.plannedEnd))"
                 : Format.span(running.startedAt, running.plannedEnd))
        } else {
            Text(Format.span(model.now, model.now.addingTimeInterval(TimeInterval(model.dialMinutes * 60))))
        }
    }
}

/// The first unchecked step of the task Now is about. Clicking ticks it off and brings up the next.
private struct CurrentStep: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let row: TaskRow

    private var current: Int? { row.steps.firstIndex { !$0.done } }

    var body: some View {
        Group {
            if let index = current {
                let step = row.steps[index]
                let position = "\(index + 1) of \(row.steps.count)"
                Button {
                    model.perform { try model.store.setStep(step.id, done: true) }
                } label: {
                    HStack(spacing: Space.sm) {
                        Image(systemName: "square")
                            .foregroundStyle(.secondary)
                        Text(step.title)
                            .lineLimit(1)
                            .contentTransition(.opacity)
                        Text(position)
                            .font(Typo.meta)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    .frame(minHeight: Space.xl)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .help("Mark this step done")
                .accessibilityLabel("Current step: \(step.title), \(position)")
                .accessibilityHint("Marks this step done")
            } else {
                HStack(spacing: Space.sm) {
                    Image(systemName: "checkmark.square.fill")
                        .foregroundStyle(row.category.color)
                    Text("All \(row.steps.count) steps done")
                        .foregroundStyle(.secondary)
                }
                .frame(minHeight: Space.xl)
                .accessibilityElement(children: .combine)
            }
        }
        .font(Typo.body)
        .frame(maxWidth: 360)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: current)
    }
}

private struct Controls: View {
    @Environment(AppModel.self) private var model
    let state: NowState

    var body: some View {
        GlassEffectContainer(spacing: Space.sm) {
            HStack(spacing: Space.sm) {
                switch state {
                case .focus(let running, _):
                    Button("+5") { model.extend(5) }
                        .buttonStyle(.glass)
                        .help("Add 5 minutes (⌘+)")
                    Button { model.togglePause() } label: {
                        Label(running.isPaused ? "Resume" : "Pause",
                              systemImage: running.isPaused ? "play.fill" : "pause.fill")
                            .frame(minWidth: 96)
                    }
                    .buttonStyle(.primary(model.accent))
                    .help(running.isPaused ? "Resume (⇧⌘P)" : "Pause (⇧⌘P)")
                    Button("Finish") { model.finishEarly() }
                        .buttonStyle(.glass)
                        .help("Reflect on this block (⇧⌘Return)")
                case .rest(_, let next):
                    Button("End break") { model.stop() }
                        .buttonStyle(.glass)
                    if let next {
                        Button { model.start(next) } label: {
                            Label("Start next", systemImage: "play.fill")
                        }
                        .buttonStyle(.primary(next.category.color))
                        .help("Start \(next.task.title)")
                    }
                case .ready:
                    Button { model.start() } label: {
                        Label("Start", systemImage: "play.fill").frame(minWidth: 112)
                    }
                    .buttonStyle(.primary(model.accent))
                    .help("Start focus (⌘Return)")
                case .empty:
                    Button { model.requestQuickAdd(on: .today) } label: {
                        Label("Add Task", systemImage: "plus").frame(minWidth: 112)
                    }
                    .buttonStyle(.primary(Theme.idle))
                    .help("Add a task (⌘N)")
                case .allDone:
                    EmptyView()
                case .closed:
                    Button("Review day") { model.reviewingDay = model.snapshot.day }
                        .buttonStyle(.glass)
                }
            }
        }
    }
}
