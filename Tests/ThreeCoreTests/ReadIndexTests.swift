import Foundation
import GRDB
import Testing
@testable import ThreeCore

// The v13 migration only adds indexes. These tests pin that: an old database keeps every row, every read
// returns exactly what it returned before (including the order of ties), and the hot reads use the indexes.

private let hotNow = Date(timeIntervalSinceReferenceDate: 802_000_000.123) // A fixed instant with a fraction.

private func readIndexURL() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("three-read-index-\(UUID().uuidString)/db.sqlite")
}

/// Several days of plans, tagged tasks with repeated titles, done ties, focus with fractional seconds, a running
/// focus block, pending reflections, block hits and open exceptions inserted out of expiry order.
private func seedHotReads(_ store: Store, today: DayKey) throws {
    try store.db.write { db in
        let category = try #require(try String.fetchOne(db, sql: "SELECT id FROM category ORDER BY position LIMIT 1"))
        let stamp = today.adding(days: -10).startDate
        for (id, name) in [("tagB", "Beta"), ("tagA", "Alpha")] {
            try db.execute(sql: "INSERT INTO tag(id, name, archived, createdAt, updatedAt) VALUES(?, ?, 0, ?, ?)",
                           arguments: [id, name, stamp, stamp])
        }
        var links: [(String, String)] = []
        for offset in 0..<4 {
            let day = today.adding(days: offset - 3)
            let plan = "plan\(offset)"
            try db.execute(sql: """
                INSERT INTO dayPlan(id, day, status, source, createdAt, committedAt, updatedAt) VALUES(?, ?, 'committed', 'cli', ?, ?, ?)
                """, arguments: [plan, day, stamp, day.startDate, stamp])
            for (position, title) in ["Ship", "Ship", "Write"].enumerated() {
                let task = "t\(offset)-\(position)"
                let done = offset < 3 && position < (offset == 1 ? 3 : 2)
                // Equal doneAt within a day, so the logbook has ties to keep in their old order.
                let doneAt = done ? day.startDate.addingTimeInterval(16 * 3600 + 0.25) : nil
                try db.execute(sql: """
                    INSERT INTO task(id, dayPlanId, position, title, categoryId, blockMinutes, strict, status, notes, createdBy, updatedAt, doneAt)
                    VALUES(?, ?, ?, ?, ?, 25, 0, ?, '', 'cli', ?, ?)
                    """, arguments: [task, plan, position, title, category, done ? "done" : "todo", stamp, doneAt])
                links.append((task, "tagA"))
                if title == "Write" || position == 1 { links.append((task, "tagB")) }
                for k in 0..<2 {
                    let start = day.startDate.addingTimeInterval(Double(9 + position * 2 + k) * 3600 + 0.137 * Double(k + 1))
                    try db.execute(sql: """
                        INSERT INTO session(id, taskId, kind, plannedSeconds, startedAt, pausedSeconds, endedAt, endReason, focusRating, updatedAt)
                        VALUES(?, ?, 'focus', 1500, ?, ?, ?, 'completed', 3, ?)
                        """, arguments: ["s\(offset)-\(position)-\(k)", task, start, k * 7,
                                         start.addingTimeInterval(1234.567 + Double(k) * 61.003), stamp])
                }
            }
        }
        // Inserted in reverse, so rowid order differs from primary-key order.
        for (task, tag) in links.reversed() {
            try db.execute(sql: "INSERT INTO taskTag(taskId, tagId) VALUES(?, ?)", arguments: [task, tag])
        }
        // Two pending reflections ending at the same instant, and a running focus block on today's open task.
        for (index, task) in ["t1-2", "t2-2"].enumerated() {
            let end = today.adding(days: -1).startDate.addingTimeInterval(20 * 3600)
            try db.execute(sql: """
                INSERT INTO session(id, taskId, kind, plannedSeconds, startedAt, pausedSeconds, endedAt, endReason, updatedAt, reflectionPending)
                VALUES(?, ?, 'focus', 1500, ?, 0, ?, 'completed', ?, 1)
                """, arguments: ["pending\(1 - index)", task, end.addingTimeInterval(-1500), end, stamp])
        }
        try db.execute(sql: """
            INSERT INTO session(id, taskId, kind, plannedSeconds, startedAt, pausedSeconds, updatedAt) VALUES('running', 't3-0', 'focus', 3000, ?, 0, ?)
            """, arguments: [hotNow.addingTimeInterval(-600.5), stamp])
        try db.execute(sql: """
            INSERT INTO session(id, kind, plannedSeconds, startedAt, pausedSeconds, endedAt, endReason, updatedAt)
            VALUES('break', 'break', 300, ?, 0, ?, 'completed', ?)
            """, arguments: [today.startDate.addingTimeInterval(3600), today.startDate.addingTimeInterval(3900), stamp])
        for rule in ["r1", "r2", "r3"] {
            try db.execute(sql: "INSERT INTO blockRule(id, kind, value, createdAt, updatedAt) VALUES(?, 'domain', ?, ?, ?)",
                           arguments: [rule, "\(rule).example", stamp, stamp])
        }
        let midnight = Calendar.current.startOfDay(for: hotNow)
        let events: [(String, String, String?, Date, Date?)] = [
            ("e1", "r1", "s3-0-0", midnight.addingTimeInterval(60), nil),
            ("e2", "r1", nil, midnight.addingTimeInterval(120), nil),
            ("e3", "r2", "running", hotNow.addingTimeInterval(-30), nil),
            ("e4", "r2", "break", midnight.addingTimeInterval(-60), nil),
            ("e5", "r3", "s1-0-1", today.adding(days: -2).startDate.addingTimeInterval(36_000), nil),
            ("e6", "r1", "s0-2-0", today.adding(days: -3).startDate.addingTimeInterval(36_000), nil),
        ]
        for (id, rule, session, at, _) in events {
            try db.execute(sql: "INSERT INTO blockEvent(id, at, ruleId, sessionId, action) VALUES(?, ?, ?, ?, 'blocked')",
                           arguments: [id, at, rule, session])
        }
        // Open exceptions in rowid order x3, x2, x1 but expiring x1, x2, x3; and one that already expired.
        for (id, rule, expires) in [("x3", "r3", 300.0), ("x2", "r2", 200.0), ("x1", "r1", 100.0), ("x0", "r1", -5.0)] {
            try db.execute(sql: """
                INSERT INTO blockEvent(id, at, ruleId, sessionId, action, reason, expiresAt) VALUES(?, ?, ?, 'running', 'unblocked', 'Need it', ?)
                """, arguments: [id, hotNow.addingTimeInterval(-50), rule, hotNow.addingTimeInterval(expires)])
        }
    }
}

private struct HotReads: Equatable {
    var logbook: [LoggedDay]
    var exceptions: [BlockException]
    var hitsToday: [String: Int]
    var tags: [TagSummary]
    var archivedTags: [TagSummary]
    var reflections: [String]
    var closes: [DayCloseResult]
    var eligibleDays: [DayKey]
    var history: HistoryReport
    var stats: StatsReport

    init(_ store: Store, today: DayKey) throws {
        logbook = try store.logbook(days: 30, today: today)
        let status = try store.blockStatus(now: hotNow)
        exceptions = status.policy.exceptions
        hitsToday = status.hitsToday
        tags = try store.tagSummaries(now: hotNow)
        archivedTags = try store.tagSummaries(includeArchived: true, now: hotNow)
        reflections = try store.deferredReflections().map(\.id)
        closes = try (0..<5).map { try store.dayCloseStatus(for: today.adding(days: -$0), now: hotNow) }
        // closeEligibleDays writes, so read the same candidate query it starts from.
        eligibleDays = try store.db.read { db in
            try DayKey.fetchAll(db, sql: """
                SELECT day FROM dayPlan WHERE status = 'committed' AND deletedAt IS NULL AND day <= ?
                AND (? IS NULL OR day > ?) AND EXISTS (SELECT 1 FROM task WHERE dayPlanId = dayPlan.id AND deletedAt IS NULL)
                ORDER BY day LIMIT ?
                """, arguments: [today, nil as DayKey?, nil as DayKey?, 32])
        }
        history = try store.historyReport(from: today.adding(days: -6), through: today, now: hotNow)
        stats = try store.stats(from: today.adding(days: -13), through: today, now: hotNow)
    }
}

@Test func readsKeepTheirOrderAndValuesWhenAV12DatabaseGainsTheV13Indexes() throws {
    let url = readIndexURL()
    let today = DayKey(hotNow)
    let before: HotReads
    let rowsBefore: [String: Int]
    do {
        let old = try Store(url: url, upTo: "v12-sleep-recovery")
        try seedHotReads(old, today: today)
        before = try HotReads(old, today: today)
        rowsBefore = try tableCounts(old)
    }
    let store = try Store(url: url)
    let after = try HotReads(store, today: today)

    #expect(after == before)
    #expect(try tableCounts(store) == rowsBefore)
    #expect(try store.db.read { try String.fetchOne($0, sql: "PRAGMA integrity_check") } == "ok")
    #expect(try store.db.read { try Row.fetchAll($0, sql: "PRAGMA foreign_key_check") }.isEmpty)

    // Independent of the comparison: ties keep the order the old table scans gave them.
    let ties = try #require(after.logbook.first { $0.day == today.adding(days: -2) })
    #expect(ties.tasks.map(\.id) == ["t1-0", "t1-1", "t1-2"])
    #expect(after.exceptions.map(\.id) == ["x3", "x2", "x1"])
    #expect(after.hitsToday == ["r1": 2, "r2": 1])
    #expect(after.reflections == ["pending0", "pending1"])
}

private func tableCounts(_ store: Store) throws -> [String: Int] {
    try store.db.read { db in
        let tables = try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name NOT IN ('grdb_migrations', 'dataRevision')")
        return try Dictionary(uniqueKeysWithValues: tables.map { ($0, try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \"\($0)\"") ?? 0) })
    }
}

// MARK: Query plans

/// The hot reads, written as the Store writes them, with sample arguments. Plans don't depend on the rows:
/// the database has no ANALYZE statistics.
private func hotPlans(_ db: Database, today: DayKey) throws -> [String: String] {
    func plan(_ sql: String, _ arguments: StatementArguments = []) throws -> String {
        try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + sql, arguments: arguments)
            .map { $0["detail"] as String }.joined(separator: " | ")
    }
    func plan<T>(_ request: QueryInterfaceRequest<T>) throws -> String {
        let statement = try request.makePreparedRequest(db, forSingleResult: false).statement
        return try plan(statement.sql, statement.arguments)
    }
    let start = today.startDate, end = today.adding(days: 1).startDate
    return [
        "blockStatus hits today": try plan("""
            SELECT ruleId, COUNT(*) AS n FROM blockEvent WHERE action = 'blocked' AND at >= ? GROUP BY ruleId
            """, [start]),
        "blockPolicy open exceptions": try plan("""
            SELECT id, ruleId, reason, expiresAt FROM blockEvent WHERE action = 'unblocked' AND expiresAt > ? ORDER BY +rowid
            """, [hotNow]),
        "stats block events": try plan("""
            SELECT e.at, e.ruleId, e.sessionId, e.action, r.kind AS targetKind, r.value AS targetValue, s.kind AS sessionKind
            FROM blockEvent e LEFT JOIN blockRule r ON r.id = e.ruleId
            LEFT JOIN session s ON s.id = e.sessionId
            WHERE e.sessionId IN (?, ?, ?)
               OR (e.at >= ? AND e.at < ? AND (s.id IS NULL OR s.kind <> 'focus'))
            ORDER BY e.at, e.id
            """, ["a", "b", "c", today.adding(days: -365).startDate, end]),
        "deferredReflections": try plan(Session.filter(Column("reflectionPending") == true && Column("endedAt") != nil)
            .order(Column("endedAt"), Column("id"))),
        "dayCloseStatus unsettled focus": try plan("""
            SELECT session.* FROM session LEFT JOIN task ON task.id = session.taskId
            WHERE session.kind = 'focus' AND ((session.startedAt >= ? AND session.startedAt < ?) OR task.dayPlanId = ?)
              AND (session.endedAt IS NULL OR session.reflectionPending = 1)
            """, [start, end, "plan"]),
        "closeEligibleDays": try plan("""
            SELECT day FROM dayPlan WHERE status = 'committed' AND deletedAt IS NULL AND day <= ?
            AND (? IS NULL OR day > ?) AND EXISTS (SELECT 1 FROM task WHERE dayPlanId = dayPlan.id AND deletedAt IS NULL)
            ORDER BY day LIMIT ?
            """, [today, nil as DayKey?, nil as DayKey?, 8]),
        "logbook": try plan("""
            SELECT * FROM task WHERE status = 'done' AND deletedAt IS NULL AND doneAt >= ? ORDER BY doneAt DESC, rowid
            """, [today.adding(days: -29).startDate]),
        "tagSummaries links": try plan("""
            SELECT taskTag.tagId, task.id, task.title, task.status FROM taskTag
            JOIN task ON task.id = taskTag.taskId WHERE task.deletedAt IS NULL ORDER BY taskTag.rowid
            """),
        "running session": try plan(Session.filter(Column("endedAt") == nil)),
    ]
}

/// The index each hot read must use once v13 has run.
private let expectedIndexes: [String: [String]] = [
    "blockStatus hits today": ["blockEvent_blocked_at"],
    "blockPolicy open exceptions": ["blockEvent_open_exception"],
    "stats block events": ["blockEvent_session", "blockEvent_at"],
    "deferredReflections": ["session_reflection_pending"],
    "dayCloseStatus unsettled focus": ["session_unsettled"],
    "closeEligibleDays": ["dayPlan_committed_open"],
    "logbook": ["task_done_at"],
]

@Test func hotReadsUseTheV13IndexesOnUpgradedAndFreshDatabases() throws {
    let today = DayKey(hotNow)
    let url = readIndexURL()
    let before: [String: String]
    do {
        let old = try Store(url: url, upTo: "v12-sleep-recovery")
        try seedHotReads(old, today: today)
        before = try old.db.read { try hotPlans($0, today: today) }
    }
    let upgraded = try Store(url: url)
    let fresh = try Store(url: readIndexURL())
    for store in [upgraded, fresh] {
        let after = try store.db.read { try hotPlans($0, today: today) }
        for (name, indexes) in expectedIndexes {
            for index in indexes {
                #expect(after[name]?.contains("INDEX \(index) ") == true, "\(name): \(after[name] ?? "-")")
            }
        }
        // The link order the tag sums depend on still comes from the table itself.
        #expect(after["tagSummaries links"]?.hasPrefix("SCAN taskTag") == true, "\(after["tagSummaries links"] ?? "-")")
        let names = try store.db.read { try String.fetchAll($0, sql: "SELECT name FROM sqlite_master WHERE type = 'index' AND sql IS NOT NULL ORDER BY name") }
        #expect(Set(expectedIndexes.values.flatMap { $0 }).isSubset(of: names))
        #expect(try store.db.read { try String.fetchAll($0, sql: "SELECT identifier FROM grdb_migrations") }.contains("v13-read-indexes"))
    }
    let after = try upgraded.db.read { try hotPlans($0, today: today) }
    for name in before.keys.sorted() {
        print("PLAN \(name)\n  v12: \(before[name]!)\n  v13: \(after[name]!)")
    }
}
