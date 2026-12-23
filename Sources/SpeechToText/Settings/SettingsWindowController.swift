import AppKit
import SwiftUI
import DictationKit

/// Window controller managing the presentation of the Settings window.
///
/// Unlike the floating overlay (which is an `NSPanel` that must never become key),
/// the Settings window is an explicit user-initiated destination that is permitted
/// to become key and main (AR-13).
@MainActor
public final class SettingsWindowController: NSObject, NSWindowDelegate {

    let viewModel: SettingsViewModel
    private(set) public var settingsWindow: NSWindow?

    public init(
        secrets: any SecretsPort,
        initialShortcut: KeyCombination? = nil,
        defaults: UserDefaults = .standard,
        onShortcutChange: @escaping @MainActor (KeyCombination) throws -> Void = { _ in },
        onContinuousShortcutChange: @escaping @MainActor (KeyCombination) throws -> Void = { _ in },
        onAssistedShortcutChange: @escaping @MainActor (KeyCombination) throws -> Void = { _ in },
        onShortcutRecordingStart: @escaping @MainActor () -> Void = {},
        launchAtLoginStatus: @escaping @MainActor () -> LaunchAtLoginStatus = {
            SettingsPlatform.launchAtLoginStatus()
        },
        setLaunchAtLogin: @escaping @MainActor (Bool) throws -> LaunchAtLoginStatus = { value in
            try SettingsPlatform.setLaunchAtLogin(value)
        },
        microphonePermissionStatus: @escaping @MainActor () -> MicrophonePermissionStatus = {
            SettingsPlatform.microphonePermissionStatus()
        },
        openMicrophoneSettings: @escaping @MainActor () -> Void = {
            SettingsPlatform.openMicrophoneSettings()
        },
        accessibilityPermissionStatus: (@MainActor () -> AccessibilityPermissionStatus)? = nil,
        openAccessibilitySettings: @escaping @MainActor () -> Void = {
            SettingsPlatform.openAccessibilitySettings()
        },
        onClearHistory: (@Sendable () async throws -> PurgeResult)? = nil
    ) {
        self.viewModel = SettingsViewModel(
            secrets: secrets,
            initialShortcut: initialShortcut,
            defaults: defaults,
            onShortcutChange: onShortcutChange,
            onContinuousShortcutChange: onContinuousShortcutChange,
            onAssistedShortcutChange: onAssistedShortcutChange,
            onShortcutRecordingStart: onShortcutRecordingStart,
            launchAtLoginStatus: launchAtLoginStatus,
            setLaunchAtLogin: setLaunchAtLogin,
            microphonePermissionStatus: microphonePermissionStatus,
            openMicrophoneSettings: openMicrophoneSettings,
            accessibilityPermissionStatus: accessibilityPermissionStatus,
            openAccessibilitySettings: openAccessibilitySettings,
            onClearHistory: onClearHistory
        )
        super.init()
    }

    /// Presents the Settings window and makes it key.
    public func showSettings() {
        viewModel.refreshSystemStatus()
        if let window = settingsWindow {
            window.makeKeyAndOrderFront(nil)
            NSApplication.shared.activate(ignoringOtherApps: true)
            return
        }

        let hostingController = NSHostingController(rootView: SettingsView(viewModel: viewModel))

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: 780),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Settings"
        window.contentViewController = hostingController
        window.center()
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 560, height: 620)
        window.delegate = self

        self.settingsWindow = window

        window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    /// Closes the Settings window.
    public func closeSettings() {
        settingsWindow?.close()
    }

    /// Whether the Settings window is currently open and visible.
    public var isWindowVisible: Bool {
        settingsWindow?.isVisible ?? false
    }

    public func windowWillClose(_ notification: Notification) {
        viewModel.cancelShortcutRecording()
    }
}
