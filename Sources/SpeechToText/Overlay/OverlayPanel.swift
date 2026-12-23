import AppKit

/// A floating, non-activating panel for presenting dictation state without stealing focus.
///
/// Configured to satisfy AR-13, AD-10, and NFR-2:
/// - Uses `.borderless` and `.nonactivatingPanel` style masks.
/// - Sets `.floating` window level to remain visible above ordinary windows.
/// - Sets `.canJoinAllSpaces`, `.fullScreenAuxiliary`, and `.ignoresCycle` collection behaviors.
/// - Overrides `canBecomeKey` and `canBecomeMain` to return `false` at all times, guaranteeing
///   that showing, updating, or hiding the panel never steals keyboard focus or moves the text cursor.
public final class OverlayPanel: NSPanel {

    public init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 240, height: 48),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        self.level = .floating
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = true
        self.isMovableByWindowBackground = false
        self.isReleasedWhenClosed = false
        self.hidesOnDeactivate = false
    }

    /// Focus inviolability: The overlay panel never becomes the key window.
    override public var canBecomeKey: Bool {
        false
    }

    /// Focus inviolability: The overlay panel never becomes the main window.
    override public var canBecomeMain: Bool {
        false
    }

    /// Focus inviolability: The overlay panel never accepts first responder.
    override public var acceptsFirstResponder: Bool {
        false
    }
}

