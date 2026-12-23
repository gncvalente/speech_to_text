import Testing

import DictationKit

@Suite("KeyCombination")
struct KeyCombinationTests {

    /// Default single-shot toggle is ⌘F9 (0x65 with [.command]).
    @Test("The default toggle combination is Command-F9")
    func defaultToggleIsCommandF9() {
        let combination = KeyCombination.defaultToggle
        #expect(combination.keyCode == 0x65)
        #expect(combination.modifiers == [.command])
    }

    /// Default continuous toggle is ⌘F10 (0x6D with [.command]).
    @Test("The default continuous toggle combination is Command-F10")
    func defaultContinuousToggleIsCommandF10() {
        let combination = KeyCombination.defaultContinuousToggle
        #expect(combination.keyCode == 0x6D)
        #expect(combination.modifiers == [.command])
    }

    @Test("The default assisted toggle combination is Command-F11")
    func defaultAssistedToggleIsCommandF11() {
        #expect(KeyCombination.defaultAssistedToggle.keyCode == 0x67)
        #expect(KeyCombination.defaultAssistedToggle.modifiers == [.command])
    }

    @Test("The default toggles carry no modifier they do not need")
    func defaultTogglesCarryNoOtherModifier() {
        let standardModifiers = KeyCombination.defaultToggle.modifiers
        #expect(!standardModifiers.contains(.option))
        #expect(!standardModifiers.contains(.shift))
        #expect(!standardModifiers.contains(.control))

        let continuousModifiers = KeyCombination.defaultContinuousToggle.modifiers
        #expect(!continuousModifiers.contains(.option))
        #expect(!continuousModifiers.contains(.shift))
        #expect(!continuousModifiers.contains(.control))
    }

    @Test("Modifier keys compose and decompose as a set")
    func modifierKeysComposeAsASet() {
        let both: ModifierKeys = [.command, .option]
        #expect(both.contains(.command))
        #expect(both.contains(.option))
        #expect(both != ModifierKeys.command)
        #expect(both.union(.shift).contains(.shift))
    }

    @Test("Two combinations with the same key and modifiers are equal")
    func combinationsWithSameKeyAndModifiersAreEqual() {
        let firstStandard = KeyCombination(keyCode: 0x65, modifiers: [.command])
        let secondStandard = KeyCombination(keyCode: 0x65, modifiers: [.command])
        #expect(firstStandard == secondStandard)
        #expect(firstStandard == .defaultToggle)

        let firstContinuous = KeyCombination(keyCode: 0x6D, modifiers: [.command])
        let secondContinuous = KeyCombination(keyCode: 0x6D, modifiers: [.command])
        #expect(firstContinuous == secondContinuous)
        #expect(firstContinuous == .defaultContinuousToggle)
    }
}
