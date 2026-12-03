import AppKit
import SwiftUI
import ThreeCore

/// Three steps the person takes in any order. Nothing is written until they click Add Connection.
struct ChromeSetupSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?
    @State private var copied = false
    /// Bumped after a write; reading it in `body` makes the step re-read the files.
    @State private var revision = 0

    var body: some View {
        let setup = ChromeSetup.forThisApp
        let current = revision >= 0 && setup.isCurrent
        let link = ChromeLink(manifest: setup.manifestStatus(), launcher: setup.launcher.path, browsers: model.blocking.status.browsers,
                              chromeRunning: ChromeLink.chromeIsRunning, now: model.blocking.now)
        VStack(alignment: .leading, spacing: Space.xl) {
            Text("Set up Chrome")
                .font(Typo.heading)
            step(1, "Connect Three to Chrome") {
                Text("Three writes a copy of the extension and a file that lets only it ask Three what to block:")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                bullet(path: setup.extensionFolder.path)
                bullet(path: setup.manifestURL.path)
                DisclosureGroup("Show connection file") {
                    Text((try? setup.manifestData()).flatMap { String(data: $0, encoding: .utf8) } ?? "")
                        .font(Typo.code)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if current {
                    Label("Added", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.secondary)
                } else {
                    Button(setup.manifestStatus() == .missing ? "Add Connection" : "Update Connection") { install(setup) }
                        .buttonStyle(.borderedProminent)
                }
                if let error { ProblemRow(error) }
            }
            step(2, "Load the extension in Chrome") {
                Text("In Chrome, open chrome://extensions, turn on Developer mode, click Load unpacked and choose the extension folder. Repeat in every profile you use for work.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: Space.sm) {
                    Button(copied ? "Copied" : "Copy chrome://extensions") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString("chrome://extensions", forType: .string)
                        copied = true
                    }
                    Button("Show Folder in Finder") { NSWorkspace.shared.activateFileViewerSelecting([setup.extensionFolder]) }
                        .disabled(!FileManager.default.fileExists(atPath: setup.extensionFolder.path))
                }
                Text("Chrome warns that the extension can read and change data on all websites. That's how it stops a blocked site. It checks each address on your Mac and tells Three only which rule matched.")
                    .font(Typo.meta)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            step(3, "Wait for Chrome to connect") {
                if link.isConnected {
                    Label(link.value, systemImage: "checkmark.circle.fill")
                } else {
                    HStack(spacing: Space.sm) {
                        ProgressView().controlSize(.small)
                        Text(link.value == "Waiting for the extension" || link.value == "Not set up" ? "Waiting for Chrome…" : link.value)
                    }
                }
                if let detail = link.detail {
                    Text(detail)
                        .font(Typo.meta)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .font(Typo.body)
        .padding(Space.xl)
        .frame(width: 480)
    }

    private func step<Content: View>(_ number: Int, _ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.md) {
            Text("\(number)")
                .monospacedDigit()
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: Space.sm) {
                Text(title)
                content()
            }
        }
    }

    private func bullet(path: String) -> some View {
        Text(path)
            .font(Typo.code)
            .textSelection(.enabled)
            .lineLimit(2)
            .truncationMode(.middle)
    }

    private func install(_ setup: ChromeSetup) {
        do {
            try setup.install()
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
        revision += 1
    }
}
