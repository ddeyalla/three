import Foundation
import GRDB
import Testing
@testable import ThreeCore

/// The data revision tells a reader whether anything changed since it last loaded, whoever wrote.
@Suite struct DataRevisionTests {
    private func url() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("three-revision-\(UUID().uuidString)/db.sqlite")
    }

    @Test func everyWriterMovesItAndReadsDoNot() throws {
        let url = url()
        let app = try Store(url: url), cli = try Store(url: url)
        let start = try app.dataRevision()
        _ = try app.snapshot()
        _ = try app.blockStatus()
        #expect(try app.dataRevision() == start)
        let task = try cli.addTask(NewTask(title: "From the CLI", category: "Coding", blockMinutes: 30), source: .cli)
        let afterCLI = try app.dataRevision()
        #expect(afterCLI > start)
        try app.startFocus(taskId: task.id)
        #expect(try cli.dataRevision() > afterCLI)
    }

    /// Triggers live in the file, so a raw write, like one from an older helper that knows nothing of the revision,
    /// moves it too.
    @Test func aRawWriteMovesIt() throws {
        let store = try Store(url: url())
        let before = try store.dataRevision()
        try store.db.write { try $0.execute(sql: "UPDATE category SET colorHex = '#000000' WHERE position = 0") }
        #expect(try store.dataRevision() > before)
    }

    /// Heartbeats are deliberately silent; a hello is a change the app shows.
    @Test func aBrowserHeartbeatLeavesItAlone() throws {
        let store = try Store(url: url())
        try store.recordBrowserHello(clientId: "profile", extensionVersion: "0.3.2", hostAccess: true)
        let afterHello = try store.dataRevision()
        try store.recordBrowserHeartbeat(clientId: "profile")
        #expect(try store.dataRevision() == afterHello)
        try store.recordBrowserHello(clientId: "profile", extensionVersion: "0.3.3", hostAccess: true)
        #expect(try store.dataRevision() > afterHello)
    }

    /// A table added later without triggers would change data silently. Every table but the bookkeeping ones has all three.
    @Test func everyDataTableHasRevisionTriggers() throws {
        let store = try Store(url: url())
        let (tables, triggers) = try store.db.read { db in
            (try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'"),
             try Row.fetchAll(db, sql: "SELECT tbl_name, name FROM sqlite_master WHERE type = 'trigger' AND name LIKE '%_revision_%'"))
        }
        for table in tables where !["grdb_migrations", "dataRevision"].contains(table) {
            let names = Set(triggers.filter { ($0["tbl_name"] as String) == table }.map { $0["name"] as String })
            #expect(names == ["\(table)_revision_insert", "\(table)_revision_update", "\(table)_revision_delete"], "\(table)")
        }
    }
}
