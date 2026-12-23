import DictationKit
import SpeechToText

@MainActor
final class FakeLaunchAtLogin {
    var status: LaunchAtLoginStatus
    var nextError: Error?
    private(set) var setCount = 0

    init(status: LaunchAtLoginStatus = .notRegistered) {
        self.status = status
    }

    func setEnabled(_ enabled: Bool) throws -> LaunchAtLoginStatus {
        setCount += 1
        if let nextError {
            self.nextError = nil
            throw nextError
        }
        status = enabled ? .enabled : .notRegistered
        return status
    }
}

@MainActor
final class FakeMicrophonePermission {
    var status: MicrophonePermissionStatus
    private(set) var readCount = 0
    private(set) var openCount = 0

    init(status: MicrophonePermissionStatus = .notDetermined) {
        self.status = status
    }

    func read() -> MicrophonePermissionStatus {
        readCount += 1
        return status
    }

    func openSettings() {
        openCount += 1
    }
}

@MainActor
final class FakeAccessibilityPermission {
    var status: AccessibilityPermissionStatus
    private(set) var readCount = 0
    private(set) var openCount = 0

    init(status: AccessibilityPermissionStatus = .notGranted) {
        self.status = status
    }

    func read() -> AccessibilityPermissionStatus {
        readCount += 1
        return status
    }

    func openSettings() {
        openCount += 1
    }
}
