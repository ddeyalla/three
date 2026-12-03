import Foundation
import GRDB

public struct ReflectionPrompt: Sendable {
    public let session: Session
    public let openedAt: Date

    public init(session: Session, openedAt: Date) {
        self.session = session
        self.openedAt = openedAt
    }

    public var deadline: Date { openedAt.addingTimeInterval(120) }

    public func matches(_ current: Session?) -> Bool {
        guard let current else { return false }
        return current.id == session.id && current.kind == .focus && current.isRunning
            && current.plannedSeconds == session.plannedSeconds && current.pausedSeconds == session.pausedSeconds
            && current.pausedAt == session.pausedAt
            && current.recoveryTrimSeconds == session.recoveryTrimSeconds
    }
}

public struct DeferredReflection: Identifiable, Sendable {
    public let session: Session
    public let task: TaskRow?
    public var id: String { session.id }
}

extension Store {
    public func deferredReflections() throws -> [DeferredReflection] {
        try db.read { db in
            let sessions = try Session.filter(Column("reflectionPending") == true && Column("endedAt") != nil)
                .order(Column("endedAt"), Column("id")).fetchAll(db)
            // One read for every reflection's task, instead of a task read and a row build per reflection.
            let tasks = try FocusTask.filter(Set(sessions.compactMap(\.taskId)).contains(Column("id"))).fetchAll(db)
            let rowsById = Dictionary(uniqueKeysWithValues: try rows(for: tasks, db).map { ($0.id, $0) })
            return sessions.map { DeferredReflection(session: $0, task: $0.taskId.flatMap { rowsById[$0] }) }
        }
    }

    @discardableResult
    public func deferReflection(_ prompt: ReflectionPrompt, note: String? = nil, now: Date = Date()) throws -> Bool {
        guard now >= prompt.deadline else { return false }
        return try write { db in
            guard var current = try Session.fetchOne(db, key: prompt.session.id), prompt.matches(current) else { return false }
            current.reflectionPending = true
            try finishFocus(&current, outcome: .progress, rating: .okay, note: note, markTaskDone: false, now: now, db)
            return true
        }
    }

    public func saveDeferredReflection(_ id: String, outcome: Outcome, rating: FocusRating, note: String?,
                                       now: Date = Date()) throws {
        try write { db in
            guard var session = try Session.fetchOne(db, key: id), session.reflectionPending, !session.isRunning else {
                throw ThreeError.invalid("This reflection has already been answered or dismissed.")
            }
            session.outcome = outcome
            session.focusRating = rating
            session.note = note?.isEmpty == true ? nil : note
            session.reflectionPending = false
            session.updatedAt = now
            try session.update(db)
        }
    }

    public func dismissDeferredReflection(_ id: String, now: Date = Date()) throws {
        try write { db in
            try db.execute(sql: "UPDATE session SET reflectionPending = 0, updatedAt = ? WHERE id = ? AND reflectionPending = 1 AND endedAt IS NOT NULL",
                           arguments: [now, id])
        }
    }
}
