import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// Turns key codes into the characters the focused app will receive, using the current
/// keyboard layout and tracking dead keys (⌥E then E → é) the same way macOS does.
public final class LayoutTranslator {
    public enum Result {
        case text(String)
        /// A dead key: nothing is typed until the next key.
        case deadKey
        /// No layout data (rare); fall back to what the event reports.
        case unavailable
    }

    private var layoutSource: TISInputSource?
    private var layoutData: CFData?
    private var deadKeyState: UInt32 = 0

    /// False while an input method (Japanese, Chinese, Korean, …) is active. Those compose text
    /// in ways we can't follow, so expansion pauses rather than risk deleting the wrong text.
    public private(set) var isPlainKeyboardLayout = true

    public var hasPendingDeadKey: Bool { deadKeyState != 0 }

    public init() {
        refresh()
    }

    /// Re-reads the current keyboard layout. Call when the input source changes.
    public func refresh() {
        deadKeyState = 0

        if let current = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
           let typePointer = TISGetInputSourceProperty(current, kTISPropertyInputSourceType) {
            let type = Unmanaged<CFString>.fromOpaque(typePointer).takeUnretainedValue()
            isPlainKeyboardLayout = CFEqual(type, kTISTypeKeyboardLayout)
        } else {
            isPlainKeyboardLayout = true
        }

        layoutSource = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue()
        if let layoutSource, let dataPointer = TISGetInputSourceProperty(layoutSource, kTISPropertyUnicodeKeyLayoutData) {
            layoutData = Unmanaged<CFData>.fromOpaque(dataPointer).takeUnretainedValue()
        } else {
            layoutData = nil
        }
    }

    public func clearDeadKey() {
        deadKeyState = 0
    }

    public func translate(keyCode: UInt16, flags: CGEventFlags) -> Result {
        guard let layoutData, let bytes = CFDataGetBytePtr(layoutData) else { return .unavailable }

        var modifiers: UInt32 = 0
        if flags.contains(.maskShift) { modifiers |= UInt32(shiftKey) }
        if flags.contains(.maskAlphaShift) { modifiers |= UInt32(alphaLock) }
        if flags.contains(.maskAlternate) { modifiers |= UInt32(optionKey) }

        var length = 0
        var characters = [UniChar](repeating: 0, count: 8)
        let status = bytes.withMemoryRebound(to: UCKeyboardLayout.self, capacity: 1) { layout in
            UCKeyTranslate(
                layout,
                keyCode,
                UInt16(kUCKeyActionDown),
                (modifiers >> 8) & 0xFF,
                UInt32(LMGetKbdType()),
                OptionBits(0),
                &deadKeyState,
                characters.count,
                &length,
                &characters
            )
        }
        guard status == noErr else {
            deadKeyState = 0
            return .unavailable
        }
        if length == 0 {
            return deadKeyState != 0 ? .deadKey : .text("")
        }
        return .text(String(utf16CodeUnits: characters, count: length))
    }

    /// Finds the key (and Shift state) that types `character` on the current layout.
    /// Used by the self-test to type real keystrokes.
    public func keyStroke(for character: Character) -> (keyCode: UInt16, shift: Bool)? {
        let saved = deadKeyState
        defer { deadKeyState = saved }
        for shift in [false, true] {
            for keyCode in UInt16(0)..<128 {
                deadKeyState = 0
                if case .text(let text) = translate(keyCode: keyCode, flags: shift ? .maskShift : []),
                   text == String(character) {
                    return (keyCode, shift)
                }
            }
        }
        return nil
    }
}
