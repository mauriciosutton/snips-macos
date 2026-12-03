import CoreGraphics
import Foundation
import SnipsCore

/// Marks events Snips creates so its own event tap can recognise and ignore them.
enum SyntheticEvent {
    static let marker: Int64 = 0x534E_4950 // "SNIP"

    static func mark(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: marker)
    }

    static func isSynthetic(_ event: CGEvent) -> Bool {
        event.getIntegerValueField(.eventSourceUserData) == marker
    }
}

/// Types text into the focused app by posting keyboard events from inside the event tap
/// callback. Posting through the tap proxy puts the events exactly where the swallowed key
/// would have gone, ahead of anything the user types next, so fast typing can't interleave.
///
/// Text is typed as Unicode key events rather than pasted, so the clipboard is never touched
/// and the result doesn't depend on the keyboard layout.
struct KeyInjector {
    let proxy: CGEventTapProxy
    private let source = CGEventSource(stateID: .privateState)

    /// Some apps only read the first ~20 UTF-16 units of a Unicode key event.
    private static let chunkLength = 20

    init(proxy: CGEventTapProxy) {
        self.proxy = proxy
    }

    func deleteBackward(_ count: Int) {
        for _ in 0..<max(0, count) {
            postKey(KeyClassifier.KeyCode.delete)
        }
    }

    /// Line breaks are typed as Return with `lineBreak` modifiers (see `AppController.expand`).
    func type(_ text: String, lineBreak: CGEventFlags = .maskShift) {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
        for (index, line) in lines.enumerated() {
            if index > 0 { postKey(KeyClassifier.KeyCode.returnKey, flags: lineBreak) }
            typeLine(line)
        }
    }

    /// Re-sends a key that was held back (the space or Return that completed a trigger).
    func replay(_ event: CGEvent) {
        guard let copy = event.copy() else { return }
        SyntheticEvent.mark(copy)
        copy.tapPostEvent(proxy)
    }

    private func typeLine(_ line: Substring) {
        var chunk: [UniChar] = []
        for character in line {
            let units = Array(String(character).utf16)
            // Never split a character (emoji, accented letters) across two events.
            if !chunk.isEmpty, chunk.count + units.count > Self.chunkLength {
                postUnicode(chunk)
                chunk.removeAll(keepingCapacity: true)
            }
            chunk.append(contentsOf: units)
        }
        if !chunk.isEmpty { postUnicode(chunk) }
    }

    private func postUnicode(_ units: [UniChar]) {
        for keyDown in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: keyDown) else { continue }
            event.flags = []
            units.withUnsafeBufferPointer { buffer in
                event.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: buffer.baseAddress)
            }
            SyntheticEvent.mark(event)
            event.tapPostEvent(proxy)
        }
    }

    private func postKey(_ keyCode: UInt16, flags: CGEventFlags = []) {
        for keyDown in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: keyDown) else { continue }
            event.flags = flags
            SyntheticEvent.mark(event)
            event.tapPostEvent(proxy)
        }
    }
}
