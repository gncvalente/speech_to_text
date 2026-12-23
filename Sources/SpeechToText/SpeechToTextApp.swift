import AppKit
import SwiftUI

import DictationKit
import DictationAdapters

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var composition: AppComposition?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let composition else { return .terminateNow }
        Task { @MainActor in
            do {
                try await composition.shutdown()
                sender.reply(toApplicationShouldTerminate: true)
            } catch {
                sender.reply(toApplicationShouldTerminate: false)
            }
        }
        return .terminateLater
    }
}

/// Application shell.
///
/// The app lives entirely in the menu bar: `LSUIElement` is `YES` in
/// `Resources/Info.plist`, so there is no Dock icon and launching never steals
/// focus from the frontmost application. Pressing the toggle shortcut anywhere
/// starts and stops a dictation; the menu bar glyph is the only thing that
/// changes, and it changes without any window appearing.
@main
struct SpeechToTextApp: App {

    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var composition: AppComposition

    init() {
        DeliveryDiagnostics.runIfRequested()
        // Launch Services can encounter another copy in /Applications or an
        // explicit `open -n`. Do not register competing hotkeys or audio sessions.
        let bundleID = Bundle.main.bundleIdentifier ?? AdapterLog.subsystem
        if NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .contains(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && !$0.isTerminated }) {
            exit(0)
        }
        NSApplication.shared.setActivationPolicy(.accessory)
        let composition = AppComposition()
        composition.start()
        _composition = State(initialValue: composition)
        appDelegate.composition = composition
    }

    var body: some Scene {
        MenuBarExtra {
            Button("Paste Last Transcript") {
                Task { @MainActor in
                    guard let delivery = composition.delivery as? AXDelivery else { return }
                    switch await delivery.pasteLastTranscript() {
                    case .pasteRequested: composition.overlay.update(state: .pasteRequested)
                    case .copied: composition.overlay.update(state: .copied)
                    case .notPasted: composition.overlay.update(state: .error("Paste not sent; use Paste Last Transcript in the menu"))
                    }
                }
            }
            .disabled(!composition.status.hasLastTranscript)

            Divider()

            Button("Settings...") {
                composition.openSettings()
            }
            .keyboardShortcut(",")

            Divider()

            Button("Quit SpeechToText") {
                NSApplication.shared.terminate(nil)
            }
            .keyboardShortcut("q")
        } label: {
            Image(systemName: composition.status.state == .recording ? "mic.fill" : "mic")
        }
    }
}
