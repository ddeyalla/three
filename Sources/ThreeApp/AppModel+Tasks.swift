import ThreeCore

/// The task-list actions: choosing what the dial is about, quick add, reordering Today and scheduling.
extension AppModel {
    func select(_ row: TaskRow) {
        selectedTaskId = row.id
        dialOverride = nil
    }

    /// Puts the cursor in quick add on `preferred`, or in the Inbox when that list can't take another task.
    /// Switching lists leaves the claim to the field that appears, so the outgoing list's field can't take it.
    func requestQuickAdd(on preferred: Destination? = nil) {
        navigation.requestQuickAdd(on: preferred, todayIsFull: isTodayClosed || snapshot.activeTaskCount >= Rules.maxTasks)
    }

    func canMoveTodayTask(_ id: String, by offset: Int) -> Bool {
        guard !isTodayClosed else { return false }
        guard let index = todayRows.firstIndex(where: { $0.id == id }) else { return false }
        return todayRows.indices.contains(index + offset)
    }

    func moveTodayTask(_ id: String, by offset: Int) {
        guard canMoveTodayTask(id, by: offset), let index = todayRows.firstIndex(where: { $0.id == id }) else { return }
        perform { try store.moveTask(id, to: index + offset) }
    }

    /// A dropped card: reads the order fresh, so a reload during the drag can't shift where it lands.
    func moveTodayTask(_ id: String, toGap gap: Int) {
        guard let index = TodayOrder.destination(of: id, gap: gap, in: todayRows.map(\.id)) else { return }
        perform { try store.moveTask(id, to: index) }
    }

    /// The day a task is planned for, or nil for the inbox.
    func day(of id: String) -> DayKey? {
        if snapshot.tasks.contains(where: { $0.id == id }) { return snapshot.day }
        return upcoming.first { $0.tasks.contains { $0.id == id } }?.day
    }

    func schedule(_ row: TaskRow, on day: DayKey?) {
        perform {
            if let day, carryover.contains(where: { $0.id == row.id }) {
                _ = try store.carry(row.id, to: .day(day))
            } else {
                try store.schedule(row.id, on: day)
            }
        }
    }

    var liveCategories: [ThreeCore.Category] { snapshot.categories.filter { !$0.archived } }

    /// Quick add: `#category`, a duration and a day word override the defaults. Returns whether a task was added.
    @discardableResult
    func capture(_ text: String, defaultDay: DayKey?, categoryID: String? = nil) -> Bool {
        guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        let quick = QuickAdd.parse(text, categories: liveCategories.map(\.name), today: snapshot.day)
        guard !quick.title.isEmpty else {
            error = "Give the task a title, then add #category, a length or a day after it."
            return false
        }
        guard !liveCategories.isEmpty else { return false }
        let today = snapshot.day
        return perform {
            try store.capture(text, defaultDay: defaultDay, categoryID: categoryID, source: .app, today: today)
        }
    }
}
