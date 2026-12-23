import AppKit
import Foundation
import DictationKit

/// macOS pasteboard delivery adapter placing transcripts verbatim onto the system clipboard.
///
/// Implements `DeliveryPort` using `NSPasteboard` without modifying, trimming, or prefixing
/// the transcript text (FR-9, AR-7). Delivery never throws and always returns `.copied` (AD-4).
public final class PasteboardDelivery: DeliveryPort, Sendable {

    @MainActor public let pasteboard: NSPasteboard

    /// Creates a pasteboard delivery adapter.
    ///
    /// - Parameter pasteboard: The pasteboard to deliver text to (defaults to `NSPasteboard.general`).
    @MainActor public init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    /// Clears the clipboard and sets the verbatim transcript text.
    ///
    /// - Parameters:
    ///   - transcript: The completed transcript entity.
    ///   - target: The UI element target (ignored by pasteboard delivery).
    /// - Returns: Always returns `.copied`.
    @discardableResult
    public func deliver(_ transcript: Transcript, target: InsertionTarget? = nil) async -> DeliveryOutcome {
        await MainActor.run {
            pasteboard.clearContents()
            let item = NSPasteboardItem()
            item.setString(transcript.text, forType: .string)
            item.setData(Data(), forType: AXDelivery.transientType)
            pasteboard.writeObjects([item])
        }
        return .copied
    }
}
