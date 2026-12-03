import AppKit
import ApplicationServices
import SnipsCore

/// Reads the focused UI element in the frontmost app through the Accessibility API.
///
/// Every call has a short timeout, because these run inside the keyboard event tap and a
/// hung app must not stall typing.
enum FocusedField {
    struct Element {
        let reference: AXUIElement
        let role: String?
        let subrole: String?
        let pid: pid_t
    }

    /// Per-call Accessibility timeout, in seconds.
    static let messagingTimeout: Float = 0.08

    /// Roles where typing doesn't insert text. Sending Backspace there can do damage (in Mail's
    /// message list it deletes the selected message), so Snips never expands into them.
    static let nonTextRoles: Set<String> = [
        "AXBrowser", "AXButton", "AXCell", "AXCheckBox", "AXColorWell", "AXColumn",
        "AXDisclosureTriangle", "AXDockItem", "AXGrid", "AXImage", "AXIncrementor",
        "AXLevelIndicator", "AXLink", "AXList", "AXMenu", "AXMenuBar", "AXMenuBarItem",
        "AXMenuButton", "AXMenuItem", "AXOutline", "AXPopUpButton", "AXProgressIndicator",
        "AXRadioButton", "AXRadioGroup", "AXRow", "AXScrollBar", "AXSlider", "AXSplitter",
        "AXTabGroup", "AXTable", "AXToolbar", "AXValueIndicator",
    ]

    /// Fields known to hold several lines. Elsewhere a typed line break could submit a form or
    /// send a message, so multi-line snippets are joined into one line instead.
    static let multiLineRoles: Set<String> = ["AXTextArea"]

    /// The focused element of the frontmost app, or of app `pid` (which works even while that
    /// app is in the background).
    static func current(pid: pid_t? = nil) -> Element? {
        let root = pid.map(AXUIElementCreateApplication) ?? AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(root, messagingTimeout)
        guard let focused = attribute(root, kAXFocusedUIElementAttribute),
              CFGetTypeID(focused) == AXUIElementGetTypeID()
        else { return nil }
        let element = focused as! AXUIElement
        AXUIElementSetMessagingTimeout(element, messagingTimeout)
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        return Element(
            reference: element,
            role: attribute(element, kAXRoleAttribute) as? String,
            subrole: attribute(element, kAXSubroleAttribute) as? String,
            pid: pid
        )
    }

    /// The element's text, if it exposes it (works for elements that aren't focused).
    static func value(of element: AXUIElement) -> String? {
        AXUIElementSetMessagingTimeout(element, messagingTimeout)
        return attribute(element, kAXValueAttribute) as? String
    }

    /// True when the element is clearly not a place to type.
    static func isClearlyNotText(_ element: Element) -> Bool {
        guard let role = element.role else { return false }
        return nonTextRoles.contains(role)
    }

    static func isMultiLine(_ element: Element?) -> Bool {
        guard let role = element?.role else { return false }
        return multiLineRoles.contains(role)
    }

    /// The text before the caret, at most `limit` UTF-16 units of it, or nil when the field
    /// doesn't expose its text or has a selection.
    static func textBeforeCaret(_ element: Element, limit: Int = 12_000) -> CommandResolver.FieldText? {
        guard let value = attribute(element.reference, kAXValueAttribute) as? String,
              let rangeValue = attribute(element.reference, kAXSelectedTextRangeAttribute),
              CFGetTypeID(rangeValue) == AXValueGetTypeID()
        else { return nil }

        var range = CFRange()
        let axValue = rangeValue as! AXValue
        guard AXValueGetType(axValue) == .cfRange,
              AXValueGetValue(axValue, .cfRange, &range),
              range.length == 0
        else { return nil }

        let text = value as NSString
        guard range.location >= 0, range.location <= text.length else { return nil }
        var start = max(0, range.location - limit)
        if start > 0 {
            // Don't start in the middle of a character (an emoji, an accented letter).
            let composed = text.rangeOfComposedCharacterSequence(at: start)
            if composed.location < start { start = composed.location + composed.length }
        }
        let window = text.substring(with: NSRange(location: start, length: range.location - start))
        return CommandResolver.FieldText(
            text: window,
            isComplete: start == 0,
            textAfterCaret: text.substring(from: range.location)
        )
    }

    /// True for text fields inside web content (browsers, Electron apps, web views).
    static func isWebContent(_ element: Element) -> Bool {
        var names: CFArray?
        guard AXUIElementCopyAttributeNames(element.reference, &names) == .success,
              let list = names as? [String]
        else { return false }
        return list.contains("AXDOMIdentifier") || list.contains("AXDOMClassList")
    }

    /// Switches Snips turned on in an app, so they can be turned back off.
    struct AccessibilitySwitches {
        var manual = false
        var enhanced = false
    }

    /// Chromium-based browsers (Chrome, Comet, Arc, Brave, Edge) and Electron apps (Slack,
    /// Discord, VS Code) only expose their text fields to assistive apps once asked, and then take
    /// a second or two to do so. Electron listens for `AXManualAccessibility`; Chromium for
    /// `AXEnhancedUserInterface`, the flag VoiceOver sets. Other apps ignore both.
    ///
    /// Returns the switches that were off and are now on.
    static func enableAccessibility(pid: pid_t) -> AccessibilitySwitches {
        var switched = AccessibilitySwitches()
        guard pid > 0, pid != getpid() else { return switched }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, messagingTimeout)
        if (attribute(app, "AXManualAccessibility") as? Bool) != true {
            switched.manual = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue) == .success
        }
        if (attribute(app, "AXEnhancedUserInterface") as? Bool) != true {
            AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            // Chromium reports an error here but still switches on, so check what it says now.
            switched.enhanced = true
        }
        return switched
    }

    /// Turns off what `enableAccessibility` turned on. It slows Chrome-based browsers down and
    /// affects window managers, so it's only left on while a command needs it. Skipped while
    /// VoiceOver is running, which relies on the same switch.
    static func restoreAccessibility(pid: pid_t, _ switched: AccessibilitySwitches) {
        guard pid > 0, !NSWorkspace.shared.isVoiceOverEnabled else { return }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, messagingTimeout)
        if switched.manual {
            AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanFalse)
        }
        if switched.enhanced {
            AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse)
        }
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }
}
