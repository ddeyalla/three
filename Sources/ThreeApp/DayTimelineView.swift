import SwiftUI
import ThreeCore

struct DayTimelineView: View {
    @Environment(AppModel.self) private var model
    @State private var position = ScrollPosition()
    @State private var viewport: CGFloat = 0

    var body: some View {
        ScrollView {
            DayTimelineGrid()
                .padding(.vertical, Space.xl)
        }
        .scrollPosition($position)
        // Put now 40% down once the viewport has a real size, and again each new day.
        .onScrollGeometryChange(for: CGFloat.self, of: { $0.containerSize.height }) { _, height in
            let first = viewport == 0
            viewport = height
            if first, height > 0 { scrollToNow() }
        }
        .onChange(of: model.snapshot.day) { scrollToNow() }
    }

    private func scrollToNow() {
        let y = DayTimelineGrid.offset(of: model.now, day: model.snapshot) + Space.xl
        position.scrollTo(y: max(0, y - viewport * 0.4))
    }
}

/// Today on an hour grid: planned blocks outlined, actual sessions filled, a red line for now.
struct DayTimelineGrid: View {
    @Environment(AppModel.self) private var model
    private let hourHeight = DayTimelineGrid.hourHeight
    private let gutter: CGFloat = 60

    private nonisolated static let hourHeight: CGFloat = 60

    /// The hours shown and where each instant sits, worked out once per update: the clock ticks every second, and
    /// every row, block and the now line place themselves from it.
    private struct Layout {
        let hours: ClosedRange<Int>
        let dayStart: Date

        init(_ snap: DaySnapshot, now: Date) {
            let cal = Calendar.current
            let sessionHours = snap.sessions.map { cal.component(.hour, from: $0.startedAt) }
            hours = min(7, sessionHours.min() ?? 7, cal.component(.hour, from: now))...23
            dayStart = cal.date(bySettingHour: hours.lowerBound, minute: 0, second: 0, of: snap.day.startDate)!
        }

        var height: CGFloat { CGFloat(hours.count) * DayTimelineGrid.hourHeight }

        func y(_ date: Date) -> CGFloat {
            CGFloat(date.timeIntervalSince(dayStart) / 3600) * DayTimelineGrid.hourHeight
        }
    }

    /// Where `date` sits in the grid, for scrolling to it.
    static func offset(of date: Date, day snap: DaySnapshot) -> CGFloat {
        Layout(snap, now: date).y(date)
    }

    var body: some View {
        let layout = Layout(model.snapshot, now: model.now)
        ZStack(alignment: .topLeading) {
            grid(layout)
            blocks(layout)
            nowLine(layout)
        }
        .frame(maxWidth: .infinity, minHeight: layout.height, maxHeight: layout.height, alignment: .topLeading)
        .padding(.trailing, Space.xl)
    }

    private func grid(_ layout: Layout) -> some View {
        let nowY = layout.y(model.now)
        return ForEach(Array(layout.hours), id: \.self) { h in
            let date = Calendar.current.date(bySettingHour: h, minute: 0, second: 0, of: model.snapshot.day.startDate)!
            HStack(spacing: Space.sm) {
                Text(date.formatted(.dateTime.hour()))
                    .font(Typo.meta)
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
                    .frame(width: gutter - 8, alignment: .trailing)
                    .opacity(abs(layout.y(date) - nowY) < 12 ? 0 : 1)
                Rectangle().fill(.white.opacity(0.06)).frame(height: 1)
            }
            .offset(y: layout.y(date) - 7)
        }
    }

    private func blocks(_ layout: Layout) -> some View {
        let byTask = Dictionary(uniqueKeysWithValues: model.snapshot.tasks.map { ($0.id, $0) })
        return ZStack(alignment: .topLeading) {
            ForEach(model.snapshot.tasks.filter { row in
                row.task.status.isOpen && row.task.scheduledStart.map { DayKey($0) == model.snapshot.day } == true
            }) { row in
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(row.category.color.opacity(0.4), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    .frame(height: CGFloat(row.task.blockMinutes) / 60 * hourHeight)
                    .padding(.leading, gutter + 2)
                    .offset(y: layout.y(row.task.scheduledStart!))
            }
            if let running = model.running, !running.isPaused, running.plannedEnd > model.now {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(model.accent.opacity(0.4), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    .frame(height: CGFloat(running.plannedEnd.timeIntervalSince(running.startedAt) / 3600) * hourHeight)
                    .padding(.leading, gutter + 2)
                    .offset(y: layout.y(running.startedAt))
            }
            ForEach(model.snapshot.sessions) { s in
                let row = s.taskId.flatMap { byTask[$0] }
                let end = s.endedAt ?? s.pausedAt ?? model.now
                SessionBlock(session: s, row: row, now: model.now,
                             height: max(3, CGFloat(end.timeIntervalSince(s.startedAt) / 3600) * hourHeight - 1))
                    .padding(.leading, gutter + 2)
                    .offset(y: layout.y(s.startedAt))
            }
        }
    }

    private func nowLine(_ layout: Layout) -> some View {
        HStack(spacing: 0) {
            Text(Format.time(model.now))
                .font(Typo.meta)
                .monospacedDigit()
                .foregroundStyle(Theme.now)
                .frame(width: gutter - 8, alignment: .trailing)
                .padding(.trailing, Space.xs)
            Circle().fill(Theme.now).frame(width: 7, height: 7)
            Rectangle().fill(Theme.now).frame(height: 1)
        }
        .offset(y: layout.y(model.now) - 7)
        .accessibilityHidden(true)
    }
}

/// Calendar-style: a tinted fill with text in the same hue.
private struct SessionBlock: View {
    let session: Session
    let row: TaskRow?
    let now: Date
    let height: CGFloat

    var body: some View {
        let isBreak = session.kind == .break
        let color = isBreak ? Color.white : (row?.category.color ?? Theme.idle)
        Color.clear
            .frame(height: height)
            .glassEffect(isBreak ? .regular : .regular.tint(color.opacity(0.35)), in: .rect(cornerRadius: Radius.block))
            .overlay(alignment: .topLeading) {
                // An 11pt label fits from 14pt up; shorter blocks stay a bar.
                if height >= 14 {
                    HStack(spacing: Space.xs) {
                        Text(isBreak ? "Break" : (row?.task.title ?? "Focus"))
                            .font(Typo.meta)
                            .foregroundStyle(isBreak ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text(Format.duration(session.elapsed(at: now)))
                            .font(Typo.meta)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, Space.sm)
                    .padding(.top, height >= 20 ? Space.xs : 0)
                    .frame(maxHeight: height, alignment: height >= 20 ? .top : .center)
                }
            }
            .accessibilityElement(children: .combine)
    }
}
