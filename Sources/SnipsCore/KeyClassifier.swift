import Foundation

public struct KeyModifiers: OptionSet, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let shift = KeyModifiers(rawValue: 1 << 0)
    public static let control = KeyModifiers(rawValue: 1 << 1)
    public static let option = KeyModifiers(rawValue: 1 << 2)
    public static let command = KeyModifiers(rawValue: 1 << 3)
}

/// How a key press should be handled before it reaches the engine.
public enum KeyClass: Equatable, Sendable {
    /// The key's meaning doesn't depend on the keyboard layout.
    case input(KeyInput)
    /// ⌘V. Snips doesn't read the clipboard; the engine only notes that text was inserted.
    case paste
    /// A character key: translate it through the current keyboard layout.
    case characters
}

/// Maps raw key codes (macOS virtual key codes, which name physical keys) to engine input.
public enum KeyClassifier {
    public enum KeyCode {
        public static let returnKey: UInt16 = 36
        public static let tab: UInt16 = 48
        public static let space: UInt16 = 49
        public static let delete: UInt16 = 51
        public static let escape: UInt16 = 53
        public static let keypadClear: UInt16 = 71
        public static let keypadEnter: UInt16 = 76
        public static let help: UInt16 = 114
        public static let home: UInt16 = 115
        public static let pageUp: UInt16 = 116
        public static let forwardDelete: UInt16 = 117
        public static let end: UInt16 = 119
        public static let pageDown: UInt16 = 121
        public static let leftArrow: UInt16 = 123
        public static let rightArrow: UInt16 = 124
        public static let downArrow: UInt16 = 125
        public static let upArrow: UInt16 = 126
        /// F1–F20.
        public static let functionKeys: Set<UInt16> = [
            122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90,
        ]
    }

    /// Keys that move the caret or change text in ways the engine can't follow.
    private static let caretKeys: Set<UInt16> = [
        KeyCode.escape, KeyCode.keypadClear, KeyCode.help, KeyCode.home, KeyCode.pageUp,
        KeyCode.forwardDelete, KeyCode.end, KeyCode.pageDown,
        KeyCode.leftArrow, KeyCode.rightArrow, KeyCode.downArrow, KeyCode.upArrow,
    ]

    /// - Parameter characters: what the key event itself reports (used to recognise ⌘V on any layout).
    public static func classify(keyCode: UInt16, modifiers: KeyModifiers, characters: String?) -> KeyClass {
        if modifiers.contains(.command) || modifiers.contains(.control) {
            if modifiers.contains(.command), !modifiers.contains(.control),
               characters?.lowercased() == "v" {
                return .paste
            }
            return .input(.reset)
        }

        switch keyCode {
        case KeyCode.delete:
            // ⌥⌫ deletes a whole word; we can't know how long it is.
            return .input(modifiers.contains(.option) ? .reset : .backspace)
        case KeyCode.returnKey, KeyCode.keypadEnter:
            // Shift- or Option-Return adds a line inside the field (and doesn't send in chat apps).
            if modifiers.contains(.shift) || modifiers.contains(.option) { return .input(.lineBreak) }
            return .input(.returnKey)
        case KeyCode.tab:
            return .input(modifiers.contains(.shift) ? .reset : .tab)
        case _ where caretKeys.contains(keyCode) || KeyCode.functionKeys.contains(keyCode):
            return .input(.reset)
        default:
            return .characters
        }
    }

    /// Turns the characters a key produced into engine input. Empty output, control characters
    /// and the private-use codes macOS gives function keys all mean "can't follow": reset.
    public static func input(forCharacters characters: String) -> KeyInput {
        guard !characters.isEmpty else { return .reset }
        for scalar in characters.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F || (0xF700...0xF8FF).contains(scalar.value) {
                return .reset
            }
        }
        return .text(characters)
    }
}
