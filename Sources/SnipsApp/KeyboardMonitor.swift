import CoreGraphics
import Foundation
import os

/// A session-wide keyboard event tap. Needs Accessibility permission.
///
/// The callback runs on the main run loop. The handler returns true to swallow an event.
final class KeyboardMonitor {
    typealias Handler = (_ proxy: CGEventTapProxy, _ type: CGEventType, _ event: CGEvent) -> Bool

    private static let log = Logger(subsystem: AppInfo.bundleIdentifier, category: "KeyboardMonitor")

    fileprivate let handler: Handler
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    deinit {
        stop()
    }

    var isRunning: Bool { tap != nil }

    var isEnabled: Bool {
        guard let tap else { return false }
        return CGEvent.tapIsEnabled(tap: tap)
    }

    /// Installs the tap. Returns false if macOS refuses (usually: no Accessibility permission).
    @discardableResult
    func start() -> Bool {
        if tap != nil { return true }

        let types: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << CGEventMask($1.rawValue)) }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: eventTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            Self.log.error("Couldn't create the keyboard event tap")
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap
        self.runLoopSource = source
        return true
    }

    func stop() {
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }
        tap = nil
        runLoopSource = nil
    }

    /// macOS disables a tap whose callback is slow, or on some secure-input transitions.
    func reenable() {
        guard let tap, !CGEvent.tapIsEnabled(tap: tap) else { return }
        Self.log.notice("Re-enabling the keyboard event tap")
        CGEvent.tapEnable(tap: tap, enable: true)
    }
}

private func eventTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let monitor = Unmanaged<KeyboardMonitor>.fromOpaque(userInfo).takeUnretainedValue()

    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        monitor.reenable()
    }
    let swallow = monitor.handler(proxy, type, event)
    return swallow ? nil : Unmanaged.passUnretained(event)
}
