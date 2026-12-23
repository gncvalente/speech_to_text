import AppKit
import SwiftUI

/// Coordinates the presentation, lifecycle, and auto-dismissal of the dictation overlay panel.
///
/// Ensures focus inviolability (AR-13, AD-10) by managing an `OverlayPanel` that never becomes key or main,
/// and displaying it using non-activating window ordering (`orderFrontRegardless()`).
///
/// Success and terminal confirmation states automatically dismiss after 2.0 seconds driven by
/// `OverlayState.autoDismisses`, while error states persist until explicitly dismissed or superseded.
@MainActor
public final class OverlayController {

    /// The underlying non-activating floating panel.
    public let panel: OverlayPanel

    /// The current display state.
    public private(set) var state: OverlayState = .idle

    /// Configurable auto-dismiss duration (default: 2.0s).
    public var autoDismissDuration: TimeInterval = 2.0

    private var dismissTask: Task<Void, Never>?

    public init(panel: OverlayPanel = OverlayPanel()) {
        self.panel = panel
        self.updateContentView()
    }

    /// Updates the overlay state, repositioning and displaying or dismissing the panel accordingly.
    public func update(state: OverlayState) {
        dismissTask?.cancel()
        dismissTask = nil

        self.state = state
        updateContentView()

        if state == .idle {
            panel.orderOut(nil)
        } else {
            positionPanel()
            panel.orderFrontRegardless()

            if state.autoDismisses {
                let duration = autoDismissDuration
                guard duration > 0, duration.isFinite else {
                    self.dismiss()
                    return
                }
                dismissTask = Task { @MainActor [weak self] in
                    do {
                        try await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
                        guard !Task.isCancelled else { return }
                        self?.dismiss()
                    } catch {
                        // Task cancelled
                    }
                }
            }
        }
    }

    /// Explicitly dismisses the overlay and returns to `.idle`.
    public func dismiss() {
        update(state: .idle)
    }

    /// Positions the overlay horizontally centered near the top of the main screen's visible area.
    public func positionPanel() {
        let screen = NSScreen.main ?? NSScreen.screens.first
        guard let screen else { return }

        let screenFrame = screen.visibleFrame
        if let contentView = panel.contentView {
            let fitting = contentView.fittingSize
            if fitting.width > 0 && fitting.height > 0 {
                panel.setContentSize(fitting)
            }
        }
        let panelSize = panel.frame.size
        let x = screenFrame.midX - (panelSize.width / 2)
        let y = screenFrame.maxY - panelSize.height - 24

        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }

    private func updateContentView() {
        let view = OverlayView(
            state: state,
            onDismiss: { [weak self] in
                Task { @MainActor in
                    self?.dismiss()
                }
            }
        )
        panel.contentView = NSHostingView(rootView: view)
    }
}
