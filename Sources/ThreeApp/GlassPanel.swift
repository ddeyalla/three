import AppKit
import SwiftUI

/// The floating glass panel the reflection prompt and the block overlay share: borderless and nonactivating, above
/// other windows on every Space, clipped to the glass shape, and risen into place as it fades in.
@MainActor
enum GlassPanel {
    static func configure(_ panel: NSPanel, title: String) {
        panel.level = .floating
        panel.title = title
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
    }

    static let styleMask: NSWindow.StyleMask = [.borderless, .nonactivatingPanel]

    /// The content clipped to the glass shape, so no square corners or shadow show around it.
    static func host(_ content: AnyView) -> NSHostingView<AnyView> {
        let host = NSHostingView(rootView: content)
        host.wantsLayer = true
        host.layer?.cornerRadius = Radius.panel
        host.layer?.cornerCurve = .continuous
        host.layer?.masksToBounds = true
        return host
    }

    /// Fades the panel in while it rises 10 points to `target`, or only fades with Reduce Motion. `order` brings it
    /// forward between placing it and starting the animation.
    static func rise(_ panel: NSPanel, to target: NSPoint, size: CGSize? = nil, order: () -> Void = {}) {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let start = NSPoint(x: target.x, y: target.y - (reduceMotion ? 0 : 10))
        if let size {
            panel.setFrame(NSRect(origin: start, size: size), display: false)
        } else {
            panel.setFrameOrigin(start)
        }
        panel.alphaValue = 0
        order()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.24
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)
            panel.animator().alphaValue = 1
            panel.animator().setFrameOrigin(target)
        }
    }
}

/// A panel that can take keys without activating Three. Never full-screen, never modal.
class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }

    convenience init() {
        self.init(contentRect: .zero, styleMask: GlassPanel.styleMask, backing: .buffered, defer: false)
    }
}
