import Foundation
import Testing
@testable import ThreeCore

// THREE_DB can put the database anywhere, such as /tmp, where the default ~/Library parent no longer hides it.

private func mode(_ url: URL) throws -> Int {
    try #require(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
}

@Test func aNewDatabaseAndTheFoldersStoreCreatesAreOwnerOnly() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("three-mode-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("a/b/three.sqlite")
    let store = try Store(url: url)
    try store.db.write { try $0.execute(sql: "CREATE TABLE probe(x)") }
    #expect(try mode(root) == 0o700)
    #expect(try mode(url.deletingLastPathComponent()) == 0o700)
    for file in ["three.sqlite", "three.sqlite-wal", "three.sqlite-shm"] {
        #expect(try mode(url.deletingLastPathComponent().appendingPathComponent(file)) == 0o600, "\(file)")
    }
}

@Test func anExistingFolderKeepsItsMode() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("three-mode-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
    let url = root.appendingPathComponent("three.sqlite")
    _ = try Store(url: url)
    #expect(try mode(root) == 0o755)
    #expect(try mode(url) == 0o600)
}
