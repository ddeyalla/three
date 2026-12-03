import Foundation
import Testing
@testable import ThreeCore

/// Chrome can start two native hosts at once, and the app and CLI open the same file. On a brand-new database
/// they must not both run v1 ("table already exists"): the migrator reads applied migrations outside its transaction.
@Test func storesOpeningANewDatabaseAtOnceAllMigrate() throws {
    for _ in 0..<5 {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("three-race-\(UUID().uuidString)/db.sqlite")
        let failures = LockedFailures()
        DispatchQueue.concurrentPerform(iterations: 6) { _ in
            do { _ = try Store(url: url) } catch { failures.add("\(error)") }
        }
        #expect(failures.all.isEmpty, "\(failures.all)")
    }
}

private final class LockedFailures: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ item: String) { lock.withLock { items.append(item) } }
    var all: [String] { lock.withLock { items } }
}
