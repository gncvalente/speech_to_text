import AppKit
import ApplicationServices
import DictationAdapters
import DictationKit

/// An opt-in check in the actual signed application, without audio, API keys,
/// database access or synthetic events directed at the user's documents.
@MainActor
enum DeliveryDiagnostics {
    static func runIfRequested() {
        let arguments = CommandLine.arguments
        guard arguments.contains("--diagnose-permissions") || arguments.contains("--check-paste") else { return }
        let accessibility = AXIsProcessTrusted()
        let eventPosting = CGPreflightPostEventAccess()
        print("bundle=\(Bundle.main.bundleIdentifier ?? "unbundled")")
        print("path=\(Bundle.main.bundleURL.path)")
        print("accessibility=\(accessibility) event-posting=\(eventPosting)")
        guard accessibility && eventPosting else {
            print("FAIL: grant Accessibility to this signed app, quit it, and rerun this check.")
            exit(2)
        }
        guard arguments.contains("--check-paste") else { exit(0) }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 520, height: 180),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "SpeechToText — native paste check"
        window.isReleasedWhenClosed = false
        let editor = DelayedPasteTextView(frame: NSRect(x: 0, y: 0, width: 520, height: 180))
        editor.isRichText = false
        editor.string = "Before [replace me] After"
        editor.setSelectedRange((editor.string as NSString).range(of: "[replace me]"))
        window.contentView = editor

        let menu = NSMenu()
        let edit = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: "Edit")
        submenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.submenu = submenu
        menu.addItem(edit)
        app.mainMenu = menu

        Task { @MainActor in
            let previousApplication = NSWorkspace.shared.frontmostApplication
            app.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            window.makeFirstResponder(editor)
            let focusDeadline = ContinuousClock.now + .seconds(3)
            while NSWorkspace.shared.frontmostApplication != NSRunningApplication.current || !window.isKeyWindow {
                guard ContinuousClock.now < focusDeadline else {
                    print("FAIL: diagnostic window did not get focus")
                    exit(3)
                }
                try? await Task.sleep(for: .milliseconds(20))
            }
            let board = NSPasteboard.general
            guard let snapshot = AXDelivery.captureSnapshot(from: board) else {
                print("FAIL: cannot preserve clipboard for diagnostic")
                exit(3)
            }
            let segments = ["perché, caffè ☕", " seconda frase", " terza frase"]
            let delivery = AXDelivery(restoreDelay: .seconds(1))
            // This diagnostic explicitly targets its own window. Normal capture
            // excludes our Settings window and captures the user's external app.
            let target = InsertionTarget(payload: { NSRunningApplication.current })
            var accumulated = ""
            var passed = true
            var stagedCount: Int?
            // Keep the same editor and caret for every paste: no click, keystroke,
            // activation or selection reset may hide a stuck synthetic modifier.
            for (index, text) in segments.enumerated() {
                let result = await delivery.deliver(Transcript(id: DictationID(), text: text), target: target)
                stagedCount = result == .pasteRequested ? board.changeCount : nil
                accumulated += text
                let expected = "Before \(accumulated) After"
                let deadline = ContinuousClock.now + .seconds(3)
                while result == .pasteRequested && editor.string != expected && ContinuousClock.now < deadline {
                    try? await Task.sleep(for: .milliseconds(20))
                }
                let inserted = editor.string == expected
                let retained = board.string(forType: .string) == text
                let sessionCommand = CGEventSource.flagsState(.combinedSessionState).contains(.maskCommand)
                let hardwareCommand = CGEventSource.flagsState(.hidSystemState).contains(.maskCommand)
                print("paste=\(index + 1) outcome=\(result.rawValue) insertion=\(inserted) transcript-retained=\(retained) session-command=\(sessionCommand) hardware-command=\(hardwareCommand) failure=\(delivery.lastFailure ?? "none")")
                guard inserted && retained && sessionCommand == hardwareCommand else {
                    passed = false
                    break
                }
            }
            // The probe owns no real transcript. Clean up only its own clipboard.
            if let stagedCount, board.changeCount == stagedCount {
                AXDelivery.restore(snapshot: snapshot, to: board)
            }
            window.close()
            if NSWorkspace.shared.frontmostApplication == NSRunningApplication.current {
                previousApplication?.activate()
            }
            print(passed ? "PASS: three native pastes without user input, each with a 300 ms clipboard-read delay and no stuck Command" : "FAIL: native paste check")
            exit(passed ? 0 : 1)
        }
        app.run()
        exit(3)
    }
}

@MainActor
private final class DelayedPasteTextView: NSTextView {
    override func paste(_ sender: Any?) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            self?.readClipboard()
        }
    }

    private func readClipboard() { super.paste(nil) }
}
