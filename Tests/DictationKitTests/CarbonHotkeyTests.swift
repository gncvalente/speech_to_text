import Testing

import DictationKit
@testable import DictationAdapters

/// Review follow-up, Story 1.2: `ModifierKeys.carbonFlags` is pure,
/// side-effect-free logic with no dependency on the live Carbon runtime, so
/// it is exercised here through `@testable import` rather than by
/// instantiating `CarbonHotkey` — which would register a real system-wide
/// hotkey and violate AD-13 (`make test` stays offline and unpermitted).
@Suite("CarbonHotkey modifier translation")
struct CarbonHotkeyTests {

    @Test("Command-Option maps to cmdKey and optionKey")
    func commandOptionMapsToCmdKeyAndOptionKey() {
        let flags: ModifierKeys = [.command, .option]
        #expect(flags.carbonFlags == UInt32(0x0100) | UInt32(0x0800))
    }

    @Test("Each modifier maps to its own Carbon bit, independently")
    func eachModifierMapsToItsOwnBit() {
        #expect(ModifierKeys.command.carbonFlags == 0x0100)
        #expect(ModifierKeys.option.carbonFlags == 0x0800)
        #expect(ModifierKeys.shift.carbonFlags == 0x0200)
        #expect(ModifierKeys.control.carbonFlags == 0x1000)
    }

    @Test("No modifiers maps to no bits")
    func noModifiersMapsToNoBits() {
        let flags: ModifierKeys = []
        #expect(flags.carbonFlags == 0)
    }

    @MainActor
    @Test("handleHotkeyPressed dispatches identifiers for all three modes")
    func handleHotkeyPressedDispatchesCorrectly() {
        let hotkey = CarbonHotkey()
        let standardCount = TestCounter()
        let continuousCount = TestCounter()
        let assistedCount = TestCounter()

        hotkey.onToggle[.standard] = { standardCount.count += 1 }
        hotkey.onToggle[.continuous] = { continuousCount.count += 1 }
        hotkey.onToggle[.assisted] = { assistedCount.count += 1 }

        let status1 = hotkey.handleHotkeyPressed(id: 1)
        #expect(status1 == 0) // noErr
        #expect(standardCount.count == 1)
        #expect(continuousCount.count == 0)

        let status2 = hotkey.handleHotkeyPressed(id: 2)
        #expect(status2 == 0) // noErr
        #expect(standardCount.count == 1)
        #expect(continuousCount.count == 1)

        let status3 = hotkey.handleHotkeyPressed(id: 3)
        #expect(status3 == 0)
        #expect(assistedCount.count == 1)

        let statusUnknown = hotkey.handleHotkeyPressed(id: 99)
        #expect(statusUnknown != 0) // eventNotHandledErr
        #expect(standardCount.count == 1)
        #expect(continuousCount.count == 1)
    }
}

private final class TestCounter: @unchecked Sendable {
    var count = 0
}
