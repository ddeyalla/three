import Foundation
import Testing
import ThreeCore
@testable import ThreeApp

/// The Chrome setup step says "Added" only while the copy Chrome loads is this build's extension, byte for byte.
struct ExtensionCopyTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("three-copy-\(UUID().uuidString)")

    private func setup() throws -> ChromeSetup {
        let fm = FileManager.default
        let setup = ChromeSetup(launcher: root.appendingPathComponent("Three.app/Contents/Helpers/three-native-host"),
                                bundledExtension: root.appendingPathComponent("Three.app/Contents/Resources/ChromeExtension"),
                                extensionFolder: root.appendingPathComponent("Support/ChromeExtension"),
                                browserDataFolder: root.appendingPathComponent("Chrome"))
        try fm.createDirectory(at: setup.browserDataFolder, withIntermediateDirectories: true)
        try fm.createDirectory(at: setup.launcher.deletingLastPathComponent(), withIntermediateDirectories: true)
        fm.createFile(atPath: setup.launcher.path, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])
        try fm.createDirectory(at: setup.bundledExtension.appendingPathComponent("icons"), withIntermediateDirectories: true)
        let manifest = #"{"key": "KEY", "version": "\#(ChromeExtension.version)"}"#
        try Data(manifest.utf8).write(to: setup.bundledExtension.appendingPathComponent("manifest.json"))
        try Data("// blocks".utf8).write(to: setup.bundledExtension.appendingPathComponent("background.js"))
        try Data([1, 2, 3]).write(to: setup.bundledExtension.appendingPathComponent("icons/16.png"))
        try setup.install()
        return setup
    }

    @Test func aFreshCopyIsCurrentAndFinderLitterDoesNotChangeThat() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let setup = try setup()
        #expect(setup.isCurrent)
        try Data("finder".utf8).write(to: setup.extensionFolder.appendingPathComponent(".DS_Store"))
        #expect(setup.isCurrent)
    }

    @Test func anEditedCopyWithTheSameVersionIsNotCurrentUntilReinstalled() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let setup = try setup()
        try Data("// blocks nothing".utf8).write(to: setup.extensionFolder.appendingPathComponent("background.js"))
        #expect(!setup.isCurrent)
        try setup.install()
        #expect(setup.isCurrent)
    }

    @Test func aCopyMissingAFileIsNotCurrent() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let setup = try setup()
        try FileManager.default.removeItem(at: setup.extensionFolder.appendingPathComponent("icons/16.png"))
        #expect(!setup.isCurrent)
    }
}
