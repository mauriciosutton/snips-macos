import AppKit
import ApplicationServices
import Carbon.HIToolbox
import os
import ServiceManagement
import SnipsCore
import UniformTypeIdentifiers

public enum AppInfo {
    /// The app's bundle identifier. Falls back to the shipped one when running outside the
    /// app bundle (development builds, the self-test), so those can still find a running Snips.
    public static let bundleIdentifier = Bundle.main.bundleIdentifier ?? "app.snips.Snips"

    /// Posted by a second copy of Snips as it quits, so the running one can say it's there.
    public static let alreadyRunningNotification = NSNotification.Name(bundleIdentifier + ".alreadyRunning")
}

/// Owns the event tap, the snippet store and the menu bar item.
@MainActor
public final class AppController: NSObject, NSMenuDelegate {
    public enum Status: Equatable {
        case starting
        case active
        case paused
        case needsPermission
        case tapFailed
    }

    private static let log = Logger(subsystem: AppInfo.bundleIdentifier, category: "App")
    private static let accessibilitySettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
    )!

    /// How long a command may wait for the text field to catch up with the keystrokes. The
    /// keyboard is held for this long at most, once per command.
    private static let commandReadDeadline: TimeInterval = 0.35

    public let store: SnippetStore
    private var engine = ExpansionEngine()
    private let translator = LayoutTranslator()
    private let hud = HUD()
    private var monitor: KeyboardMonitor!
    private var statusItem: NSStatusItem?
    private var timer: Timer?
    private var isReadingFile = false
    private var lastReportedFileProblem: String?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    /// Apps asked to expose their text fields for a command (see `prepareFieldForCommand`).
    private var accessibilityRequests: [pid_t: AccessibilityRequest] = [:]

    private struct AccessibilityRequest {
        let date: Date
        let switched: FocusedField.AccessibilitySwitches
    }

    /// How long an app gets to expose its fields after being asked (Chromium takes ~2 s).
    private static let accessibilityWarmUp: TimeInterval = 5
    /// Switches turned on for a command are turned off again after this long at the latest
    /// (as long as a command can stay pending, see `ExpansionEngine.pendingCommandLifetime`).
    private static let accessibilityCooldown: TimeInterval = ExpansionEngine.pendingCommandLifetime

    /// The app and the text field the current (or pending) command was typed in. A Return
    /// anywhere else is let through and leaves the command pending.
    private var commandPID: pid_t?
    private var commandElement: AXUIElement?
    /// A fingerprint of what followed the caret in that field when the command was started.
    private var commandFollowingText: CommandResolver.FollowingText?
    /// True once the caret moved in the command's app (a click, an arrow key), after which
    /// what follows the caret there no longer says anything about the command.
    private var commandCaretMoved = false

    /// Terminals show multi-line text areas, but a line break there runs a shell command.
    private static let terminalBundleIDs: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "dev.warp.Warp",
        "net.kovidgoyal.kitty", "org.alacritty", "io.alacritty", "com.github.wez.wezterm",
        "com.mitchellh.ghostty", "co.zeit.hyper", "com.raphaelamorim.rio", "com.tabby",
    ]

    public private(set) var status: Status = .starting {
        didSet { if status != oldValue { updateStatusIcon() } }
    }

    private var isPaused = false

    /// Called after every expansion or command; used by the self-test.
    public var onActivity: (() -> Void)?

    /// Reports how each Return on a command line was decided; used by the self-test.
    public var onCommandDecision: ((String) -> Void)?

    public init(store: SnippetStore) {
        self.store = store
        super.init()
        monitor = KeyboardMonitor { [unowned self] proxy, type, event in
            MainActor.assumeIsolated { self.handle(proxy: proxy, type: type, event: event) }
        }
    }

    // MARK: Lifecycle

    /// - Parameter interactive: false for the self-test: no menu bar item, welcome or alerts.
    public func start(interactive: Bool = true) {
        report(store.reload(), initial: true)
        engine.update(snippets: store.snippets)
        if interactive { installStatusItem() }
        observeSystem()

        if interactive {
            if !UserDefaults.standard.bool(forKey: DefaultsKey.hasLaunchedBefore) {
                UserDefaults.standard.set(true, forKey: DefaultsKey.hasLaunchedBefore)
                showWelcome()
            } else if !AXIsProcessTrusted() {
                showPermissionAlert()
            }
        }

        refreshPermission()
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshPermission()
                self?.reloadIfFileChanged()
                self?.forgetFinishedCommand()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    public func stop() {
        timer?.invalidate()
        timer = nil
        monitor.stop()
        // Don't leave other apps in their slower accessibility mode after Snips quits.
        for pid in Array(accessibilityRequests.keys) { finishAccessibilityRequest(pid: pid) }
        for (center, observer) in observers { center.removeObserver(observer) }
        observers.removeAll()
    }

    /// Starts the event tap once Accessibility access is granted, and stops it if it's revoked
    /// (a tap left running without permission can stall keyboard input).
    private func refreshPermission() {
        if AXIsProcessTrusted() {
            if !monitor.isRunning {
                let wasWaiting = status == .needsPermission
                if monitor.start() {
                    engine.reset()
                    status = isPaused ? .paused : .active
                    if wasWaiting {
                        hud.show("Snips is ready", detail: "Type /add name text and press Return to save a snippet.")
                    }
                } else {
                    status = .tapFailed
                }
            } else {
                monitor.reenable()
                if status == .tapFailed || status == .needsPermission || status == .starting {
                    status = isPaused ? .paused : .active
                }
            }
        } else {
            if monitor.isRunning {
                monitor.stop()
                Self.log.notice("Accessibility access was revoked; stopped listening")
            }
            status = .needsPermission
        }
    }

    // MARK: Keyboard handling

    /// Returns true to swallow the event.
    private func handle(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent) -> Bool {
        guard type == .keyDown else {
            // Mouse clicks and tap interruptions: the caret may have moved.
            if type != .tapDisabledByTimeout && type != .tapDisabledByUserInput, clickIsInCommandApp(event) {
                noteCaretMove()
            }
            resetTracking()
            return false
        }
        if SyntheticEvent.isSynthetic(event) { return false }
        guard status == .active else { return false }
        if NSApp.isActive {
            // Typing in Snips' own dialogs.
            engine.reset()
            return false
        }
        guard translator.isPlainKeyboardLayout else {
            engine.reset()
            return false
        }

        guard let input = input(for: event) else { return false }
        if input == .reset {
            let flags = event.flags
            var modifiers: KeyModifiers = []
            if flags.contains(.maskCommand) { modifiers.insert(.command) }
            noteCaretMove(
                keyCode: UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode)),
                modifiers: modifiers,
                characters: Self.reportedCharacters(of: event)
            )
        }
        if case .text = input, event.getIntegerValueField(.keyboardEventAutorepeat) != 0 {
            // A held key may open the accent menu instead of repeating, so the line can no
            // longer be known from keystrokes alone.
            engine.markLineUncertain()
        }
        let wasTypingCommand = engine.isTypingCommand
        let swallow = perform(engine.handle(input), for: event, proxy: proxy)
        if !wasTypingCommand && engine.isTypingCommand {
            commandPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
            commandElement = nil
            commandFollowingText = nil
            commandCaretMoved = false
            Task { @MainActor [weak self] in
                self?.captureCommandField()
                self?.prepareFieldForCommand()
            }
        }
        return swallow
    }

    /// The user started typing `/add` or `/remove`. If the field can't be read (Chromium and
    /// Electron apps until asked), ask the app to expose it now, so it's ready by the time the
    /// user presses Return. Only done when a command is typed, never for ordinary typing, and
    /// undone once the command is finished.
    private func prepareFieldForCommand() {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              accessibilityRequests[pid] == nil
        else { return }
        if let field = FocusedField.current(), FocusedField.textBeforeCaret(field) != nil { return }
        let request = AccessibilityRequest(date: Date(), switched: FocusedField.enableAccessibility(pid: pid))
        accessibilityRequests[pid] = request
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.accessibilityCooldown) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.accessibilityRequests[pid]?.date == request.date else { return }
                self.finishAccessibilityRequest(pid: pid)
            }
        }
    }

    /// Remembers which text field the command is being typed in, and what follows it there.
    /// Apps that only expose their fields once asked (Chromium) take a moment, so this keeps
    /// trying for a while, even after the user switches to another app to copy something, as
    /// long as the caret in the command's app hasn't moved.
    private func captureCommandField(attempt: Int = 0) {
        guard let pid = commandPID, engine.hasUnfinishedCommand, !commandCaretMoved,
              commandFollowingText == nil
        else { return }
        if let field = FocusedField.current(pid: pid), let read = FocusedField.textBeforeCaret(field) {
            commandElement = field.reference
            commandFollowingText = CommandResolver.FollowingText(read.textAfterCaret)
            return
        }
        if commandElement == nil { commandElement = FocusedField.current(pid: pid)?.reference }
        guard attempt < 30 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            MainActor.assumeIsolated { self?.captureCommandField(attempt: attempt + 1) }
        }
    }

    /// A click only moves the command's caret if it lands in one of that app's windows (a click
    /// on another app's window just switches apps).
    private func clickIsInCommandApp(_ event: CGEvent) -> Bool {
        guard let commandPID, engine.hasUnfinishedCommand else { return false }
        let windowID = CGWindowID(truncatingIfNeeded: event.getIntegerValueField(.mouseEventWindowUnderMousePointer))
        guard windowID != 0,
              let info = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]],
              let owner = info.first?[kCGWindowOwnerPID as String] as? pid_t
        else { return true }
        return owner == commandPID
    }

    /// Notes caret moves in the command's app. Switching apps, copying and the like don't
    /// move it.
    private func noteCaretMove(keyCode: UInt16? = nil, modifiers: KeyModifiers = [], characters: String? = nil) {
        guard commandPID != nil, NSWorkspace.shared.frontmostApplication?.processIdentifier == commandPID else { return }
        if let keyCode, modifiers.contains(.command) {
            let harmless: Set<String> = ["c", "h", "m", "`", " ", "\t"]
            if keyCode == KeyClassifier.KeyCode.tab || harmless.contains(characters?.lowercased() ?? "") { return }
        }
        commandCaretMoved = true
    }

    /// A Return on another element of the command's app, after the caret moved: is it really
    /// somewhere else? Yes if that element shows no sign of the command. If it can't be read, only
    /// if it's clearly not a text field, or the command is still visible in its own field (some
    /// apps rebuild their text fields, so a different element can be the same field).
    private func returnIsElsewhere(_ focused: FocusedField.Element, head: String) -> Bool {
        if let text = FocusedField.value(of: focused.reference) {
            return !CommandResolver.showsCommand(text, head: head)
        }
        if FocusedField.isClearlyNotText(focused) { return true }
        if let commandElement, let text = FocusedField.value(of: commandElement) {
            return CommandResolver.showsCommand(text, head: head)
        }
        return false
    }

    /// Drops what Snips noted about a command once it's no longer unfinished (done, given up,
    /// expired), and switches an app's accessibility back off if Snips turned it on for it.
    private func forgetFinishedCommand() {
        guard !engine.hasUnfinishedCommand else { return }
        commandElement = nil
        commandFollowingText = nil
        for pid in Array(accessibilityRequests.keys) where !isWarmingUp(pid: pid) {
            finishAccessibilityRequest(pid: pid)
        }
    }

    private func finishAccessibilityRequest(pid: pid_t?) {
        guard let pid, let request = accessibilityRequests.removeValue(forKey: pid) else { return }
        FocusedField.restoreAccessibility(pid: pid, request.switched)
    }

    private func isWarmingUp(pid: pid_t?) -> Bool {
        guard let pid, let request = accessibilityRequests[pid] else { return false }
        return Date().timeIntervalSince(request.date) < Self.accessibilityWarmUp
    }

    private func input(for event: CGEvent) -> KeyInput? {
        let keyCode = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        let flags = event.flags
        var modifiers: KeyModifiers = []
        if flags.contains(.maskShift) { modifiers.insert(.shift) }
        if flags.contains(.maskControl) { modifiers.insert(.control) }
        if flags.contains(.maskAlternate) { modifiers.insert(.option) }
        if flags.contains(.maskCommand) { modifiers.insert(.command) }

        let reported = Self.reportedCharacters(of: event)
        switch KeyClassifier.classify(keyCode: keyCode, modifiers: modifiers, characters: reported) {
        case .input(let input):
            if translator.hasPendingDeadKey {
                translator.clearDeadKey()
                // ⌫ right after a dead key cancels the accent; nothing is deleted.
                if input == .backspace { return nil }
            }
            return input
        case .paste:
            translator.clearDeadKey()
            return .paste
        case .characters:
            switch translator.translate(keyCode: keyCode, flags: flags) {
            case .deadKey:
                return nil
            case .text(let text):
                return KeyClassifier.input(forCharacters: text)
            case .unavailable:
                return KeyClassifier.input(forCharacters: reported ?? "")
            }
        }
    }

    private static func reportedCharacters(of event: CGEvent) -> String? {
        var length = 0
        var characters = [UniChar](repeating: 0, count: 8)
        event.keyboardGetUnicodeString(maxStringLength: characters.count, actualStringLength: &length, unicodeString: &characters)
        return length > 0 ? String(utf16CodeUnits: characters, count: length) : nil
    }

    private func perform(_ decision: Decision, for event: CGEvent, proxy: CGEventTapProxy) -> Bool {
        switch decision {
        case .pass:
            return false
        case .expand(let expansion):
            return expand(expansion, event: event, proxy: proxy)
        case .command(let request):
            let swallow = runCommand(request, proxy: proxy)
            notifyActivity()
            return swallow
        }
    }

    private func expand(_ expansion: Expansion, event: CGEvent, proxy: CGEventTapProxy) -> Bool {
        var text = expansion.text
        let field = FocusedField.current()
        if let field, FocusedField.isClearlyNotText(field) {
            // Not a text field (a message list, a button, …): Backspace could do damage.
            engine.reset()
            return false
        }

        // A line break is only typed into a field known to hold several lines, and never in a
        // terminal. Elsewhere it could submit a form, send a message or run a command, so the
        // lines are joined instead.
        var lineBreak: CGEventFlags = .maskShift
        if text.contains(where: \.isNewline) {
            let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
            if let field, FocusedField.isMultiLine(field), !Self.terminalBundleIDs.contains(bundleID) {
                // Shift-Return makes a new line on the web and in chat apps without sending.
                // Native text views (Notes, Messages) take Option-Return as a plain new line.
                lineBreak = FocusedField.isWebContent(field) ? .maskShift : .maskAlternate
            } else {
                text = text.replacingOccurrences(of: "\\s*[\\r\\n]+\\s*", with: " ", options: .regularExpression)
            }
        }

        let injector = KeyInjector(proxy: proxy)
        injector.deleteBackward(expansion.deleteCount)
        injector.type(text, lineBreak: lineBreak)
        if expansion.replayKey { injector.replay(event) }
        notifyActivity()
        return true
    }

    // MARK: Commands

    /// Runs `/add` or `/remove`. Returns true to swallow the Return key.
    ///
    /// The command is read back from the text field itself whenever the app allows it, so the
    /// text that's saved and deleted is exactly what's on screen. Text that can't be verified is
    /// never deleted, and Return only goes through when the field confirms the line isn't a
    /// Snips command. See `CommandResolver`.
    private func runCommand(_ request: CommandRequest, proxy: CGEventTapProxy) -> Bool {
        let frontmost = NSWorkspace.shared.frontmostApplication
        let pid = frontmost?.processIdentifier
        let focused = FocusedField.current()
        let inCommandField: Bool? = commandElement.flatMap { command in focused.map { CFEqual(command, $0.reference) } }
        if request.caretMoved {
            if pid != commandPID {
                // A Return in another app: let it through, and keep the unfinished command
                // pending for when the user gets back to it.
                onCommandDecision?("elsewhere: another app")
                engine.commandFinished(.elsewhere)
                return false
            }
            if inCommandField == false, let focused, returnIsElsewhere(focused, head: request.head) {
                onCommandDecision?("elsewhere: another field")
                engine.commandFinished(.elsewhere)
                return false
            }
        }
        let field = readCommandField(typedLine: request.typedLine)
        let resolution = CommandResolver.resolve(
            field: field,
            request: request,
            followingText: commandFollowingText,
            snippets: store.snippets
        )
        if let onCommandDecision {
            let outcome: String
            switch resolution {
            case .run(let parsed, let verified): outcome = "run \(parsed) verified: \(verified)"
            case .passThrough: outcome = "pass through"
            case .reject(let message): outcome = "reject: \(message)"
            case .unknown: outcome = "unknown"
            }
            let place = inCommandField.map { $0 ? "command field" : "other field" } ?? "field unknown"
            onCommandDecision("\(outcome) [\(field == nil ? "unreadable" : "read"), \(place)]")
        }

        let parsed: CommandParser.Result
        let verified: Bool
        switch resolution {
        case .passThrough:
            if request.caretMoved && inCommandField != true {
                // Possibly another field Snips couldn't tell apart: keep the command pending.
                engine.commandFinished(.elsewhere)
            } else {
                engine.commandFinished(.notACommand)
                commandElement = nil
                commandFollowingText = nil
                finishAccessibilityRequest(pid: pid)
            }
            return false
        case .reject(let message):
            // Accessibility stays on: the message asks the user to fix something and try again.
            rejectCommand(message)
            return true
        case .unknown where isWarmingUp(pid: pid), .run(_, verified: false) where isWarmingUp(pid: pid):
            // The app was just asked to expose its fields and isn't ready. Return again retries.
            engine.commandFinished(.retryLater)
            NSSound.beep()
            showHUD("Snips is still connecting to \(frontmost?.localizedName ?? "this app")",
                    detail: "Press Return again in a moment.", isError: true)
            return true
        case .unknown:
            rejectCommand("Snips can't read this text field to check the command. Use Add Snippet… in the Snips menu instead.")
            return true
        case .run(let result, let isVerified):
            parsed = result
            verified = isVerified
        }

        let deleteCount: Int
        let title: String
        var detail: String?
        do {
            switch parsed {
            case .add(let name, let text, let length):
                switch try store.set(name: name, text: text) {
                case .added: title = "Saved /\(name)"
                case .updated: title = "Updated /\(name)"
                case .unchanged: title = "/\(name) is already saved"
                }
                detail = text
                deleteCount = length
            case .remove(let name, let length):
                guard try store.remove(name: name) else {
                    rejectCommand("There's no /\(name) snippet.")
                    return true
                }
                title = "Deleted /\(name)"
                deleteCount = length
            case .notACommand, .invalid:
                return false // Not produced by CommandResolver.run.
            }
        } catch {
            Self.log.error("Command failed: \(String(describing: error), privacy: .public)")
            rejectCommand(String(describing: error))
            return true
        }

        // Rich-text web editors don't always count paragraph breaks the way Backspace removes
        // them, so a command spanning lines there is only deleted when nothing is above it.
        var canDelete = verified
        if canDelete, let field, let element = FocusedField.current(), FocusedField.isWebContent(element) {
            let commandText = field.text.suffix(deleteCount)
            let above = field.text.dropLast(deleteCount)
            if commandText.contains(where: \.isNewline), !(field.isComplete && above.allSatisfy(\.isWhitespace)) {
                canDelete = false
            }
        }
        if canDelete {
            KeyInjector(proxy: proxy).deleteBackward(deleteCount)
        } else {
            detail = "Snips can't safely edit this field, so delete the command yourself."
        }
        engine.commandFinished(.completed)
        commandElement = nil
        commandFollowingText = nil
        snippetsChanged()
        finishAccessibilityRequest(pid: pid)
        showHUD(title, detail: detail)
        return true
    }

    /// Reads the text before the caret from the focused field, giving the app a moment to
    /// process keystrokes that are still queued. Returns nil when the field can't be read.
    private func readCommandField(typedLine: String?) -> CommandResolver.FieldText? {
        let deadline = Date().addingTimeInterval(Self.commandReadDeadline)
        let typedCommand = typedLine.map { String($0.drop(while: { $0 == " " || $0 == "\t" })) }
        var lastRead: CommandResolver.FieldText?
        var sameReads = 0

        while true {
            if let field = FocusedField.current(), let read = FocusedField.textBeforeCaret(field) {
                if let typedCommand {
                    if CommandResolver.currentLine(of: read.text).hasSuffix(typedCommand) { return read }
                } else {
                    // Unknown typing (a paste, a moved caret): the field must hold still for
                    // ~100 ms, so keystrokes still on their way have landed.
                    sameReads = read == lastRead ? sameReads + 1 : 0
                    if sameReads >= 2 { return read }
                }
                lastRead = read
            }
            if Date() >= deadline { return typedCommand == nil && sameReads == 0 ? nil : lastRead }
            usleep(typedCommand == nil ? 50_000 : 25_000)
        }
    }

    private func rejectCommand(_ message: String) {
        engine.commandFinished(.rejected)
        NSSound.beep()
        showHUD("Snips", detail: message + " To let this Return through to the app as typed, press Return again.", isError: true)
    }

    private func resetTracking() {
        engine.reset()
        translator.clearDeadKey()
    }

    private func notifyActivity() {
        guard let onActivity else { return }
        Task { @MainActor in onActivity() }
    }

    /// The HUD is shown after the event tap callback returns, so the callback stays fast.
    private func showHUD(_ title: String, detail: String? = nil, isError: Bool = false) {
        Task { @MainActor [hud] in hud.show(title, detail: detail, isError: isError) }
    }

    // MARK: Snippets file

    /// Picks up edits made in other apps. The file is read off the main thread, so a slow
    /// disk or a synced folder can't stall the keyboard.
    private func reloadIfFileChanged() {
        guard !isReadingFile else { return }
        isReadingFile = true
        let url = store.fileURL
        let check = store.reloadCheck
        DispatchQueue.global(qos: .utility).async {
            // Even checking the file's date happens here: a stalled disk mustn't stall typing.
            let needed = SnippetStore.needsReload(currentSignature: SnippetStore.signature(of: url), known: check)
            let state = needed ? SnippetStore.readDisk(url) : nil
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isReadingFile = false
                    guard let state else { return }
                    self.report(self.store.apply(state), initial: false)
                    self.engine.update(snippets: self.store.snippets)
                }
            }
        }
    }

    private func snippetsChanged() {
        engine.update(snippets: store.snippets)
    }

    /// Warns about a file problem once (not every two seconds while it lasts).
    private func report(_ result: SnippetStore.LoadResult, initial: Bool) {
        let problem: (title: String, detail: String)?
        switch result {
        case .loaded(_, let ignored) where ignored > 0:
            problem = ("\(ignored) entr\(ignored == 1 ? "y" : "ies") in snippets.json can't be used",
                       "Names can use letters, numbers, - and _. Text can't be empty.")
        case .unreadable(let reason):
            problem = ("Can't read your snippets file", reason)
        case .invalid(let reason):
            problem = ("snippets.json has a mistake",
                       initial ? reason : "\(reason) Keeping your previous snippets until it's fixed.")
        case .loaded, .missing:
            problem = nil
        }

        guard let problem else {
            lastReportedFileProblem = nil
            return
        }
        let key = "\(problem.title)|\(problem.detail)"
        guard key != lastReportedFileProblem else { return }
        lastReportedFileProblem = key
        Self.log.error("Snippets file problem: \(problem.title, privacy: .public)")
        showHUD(problem.title, detail: problem.detail, isError: true)
    }

    private var fileProblemDescription: String? {
        switch store.lastLoadResult {
        case .unreadable(let reason): return "Can't read snippets.json: \(reason)"
        case .invalid(let reason): return reason
        case .loaded, .missing: return nil
        }
    }

    // MARK: System events

    private func observeSystem() {
        let workspace = NSWorkspace.shared.notificationCenter
        let terminated = workspace.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated {
                if let pid = app?.processIdentifier { self?.accessibilityRequests[pid] = nil }
            }
        }
        observers.append((workspace, terminated))
        for name in [
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.sessionDidResignActiveNotification,
            NSWorkspace.screensDidSleepNotification,
        ] {
            let token = workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.resetTracking() }
            }
            observers.append((workspace, token))
        }

        let distributed = DistributedNotificationCenter.default()
        if statusItem != nil {
            let alreadyRunning = distributed.addObserver(
                forName: AppInfo.alreadyRunningNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.hud.show("Snips is already running",
                                   detail: "It's in the menu bar. To start a newer version, quit this one from its menu first.")
                }
            }
            observers.append((distributed, alreadyRunning))
        }
        let token = distributed.addObserver(
            forName: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.translator.refresh()
                self?.engine.reset()
            }
        }
        observers.append((distributed, token))
    }

    // MARK: Menu bar

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        statusItem = item
        updateStatusIcon()
    }

    private func updateStatusIcon() {
        guard let button = statusItem?.button else { return }
        let symbol: String
        switch status {
        case .needsPermission, .tapFailed: symbol = "exclamationmark.triangle"
        default: symbol = "character.cursor.ibeam"
        }
        if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Snips") {
            image.isTemplate = true
            button.image = image
            button.title = ""
        } else {
            button.image = nil
            button.title = "/s"
        }
        button.appearsDisabled = status == .paused
        button.toolTip = statusText
    }

    private var statusText: String {
        switch status {
        case .starting: return "Snips is starting…"
        case .active:
            return IsSecureEventInputEnabled()
                ? "Paused while a password field or secure app has focus"
                : "Snips is on"
        case .paused: return "Snips is paused"
        case .needsPermission: return "Snips needs Accessibility access"
        case .tapFailed: return "Snips couldn't start. Quit and reopen it."
        }
    }

    public func menuNeedsUpdate(_ menu: NSMenu) {
        reloadIfFileChanged()
        menu.removeAllItems()

        menu.addItem(disabledItem(statusText))
        if status == .needsPermission {
            menu.addItem(item("Grant Accessibility Access…", #selector(grantAccess)))
        }
        if let problem = fileProblemDescription {
            menu.addItem(disabledItem("⚠︎ " + (problem.count > 70 ? String(problem.prefix(69)) + "…" : problem)))
        }

        menu.addItem(.separator())

        let names = store.sortedNames
        if names.isEmpty {
            menu.addItem(disabledItem("No snippets yet"))
            menu.addItem(disabledItem("Type /add name text and press Return"))
        } else {
            for name in names {
                menu.addItem(snippetItem(name: name, text: store.snippets[name] ?? ""))
            }
        }

        menu.addItem(.separator())
        menu.addItem(item("Add Snippet…", #selector(addSnippet)))
        menu.addItem(item("Open Snippets File", #selector(openSnippetsFile)))

        menu.addItem(.separator())
        let pause = item("Pause Snips", #selector(togglePause))
        pause.state = isPaused ? .on : .off
        pause.isEnabled = status == .active || status == .paused
        menu.addItem(pause)
        let login = item("Open at Login", #selector(toggleOpenAtLogin))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(item("How to Use Snips", #selector(showHelp)))

        menu.addItem(.separator())
        menu.addItem(item("Quit Snips", #selector(quit), key: "q"))
    }

    private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    private func disabledItem(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func snippetItem(name: String, text: String) -> NSMenuItem {
        let item = NSMenuItem(title: "/\(name)", action: nil, keyEquivalent: "")
        let preview = text.replacingOccurrences(of: "\n", with: " ⏎ ")
        let shortPreview = preview.count > 40 ? String(preview.prefix(39)) + "…" : preview
        let title = NSMutableAttributedString(
            string: "/\(name)",
            attributes: [.font: NSFont.menuFont(ofSize: 0)]
        )
        title.append(NSAttributedString(
            string: "   \(shortPreview)",
            attributes: [.font: NSFont.menuFont(ofSize: 0), .foregroundColor: NSColor.secondaryLabelColor]
        ))
        item.attributedTitle = title

        let submenu = NSMenu()
        submenu.autoenablesItems = false
        for (title, action) in [
            ("Copy Text", #selector(copySnippet(_:))),
            ("Edit…", #selector(editSnippet(_:))),
            ("Delete…", #selector(deleteSnippet(_:))),
        ] {
            let entry = self.item(title, action)
            entry.representedObject = name
            submenu.addItem(entry)
        }
        item.submenu = submenu
        return item
    }

    // MARK: Menu actions

    @objc private func grantAccess() {
        requestAccessibility()
    }

    @objc private func addSnippet() {
        guard let result = SnippetEditor.run(title: "Add Snippet", validate: { [store] result in
            switch SnippetName.validate(result.name) {
            case .failure(let error): return error.description
            case .success(let name):
                if store.snippets[name] != nil { return "There's already a /\(name) snippet. Edit it from the menu." }
            }
            if case .failure(let error) = SnippetText.validate(result.text) { return error.description }
            return nil
        }) else { return }

        do {
            try store.set(name: result.name, text: result.text)
            snippetsChanged()
            hud.show("Saved /\(SnippetName.normalize(result.name) ?? result.name)", detail: result.text)
        } catch {
            snippetsChanged()
            SnippetEditor.showError("Couldn't save the snippet", String(describing: error))
        }
    }

    @objc private func copySnippet(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String, let text = store.snippets[name] else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        hud.show("Copied /\(name)")
    }

    @objc private func editSnippet(_ sender: NSMenuItem) {
        guard let original = sender.representedObject as? String, let text = store.snippets[original] else { return }
        guard let result = SnippetEditor.run(title: "Edit /\(original)", name: original, text: text, validate: { [store] result in
            switch SnippetName.validate(result.name) {
            case .failure(let error): return error.description
            case .success(let name):
                if name != original, store.snippets[name] != nil {
                    return "There's already a /\(name) snippet."
                }
            }
            if case .failure(let error) = SnippetText.validate(result.text) { return error.description }
            return nil
        }) else { return }

        do {
            let name = SnippetName.normalize(result.name) ?? original
            if name == original {
                try store.set(name: name, text: result.text)
            } else {
                try store.rename(original, to: name, text: result.text)
            }
            snippetsChanged()
            hud.show("Saved /\(name)", detail: result.text)
        } catch {
            snippetsChanged()
            SnippetEditor.showError("Couldn't save the snippet", String(describing: error))
        }
    }

    @objc private func deleteSnippet(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String, SnippetEditor.confirmRemoval(of: name) else { return }
        do {
            try store.remove(name: name)
            snippetsChanged()
            hud.show("Deleted /\(name)")
        } catch {
            snippetsChanged()
            SnippetEditor.showError("Couldn't delete the snippet", String(describing: error))
        }
    }

    @objc private func openSnippetsFile() {
        do {
            try store.createFileIfMissing()
            snippetsChanged()
        } catch {
            SnippetEditor.showError("Couldn't create the snippets file", String(describing: error))
            return
        }
        let url = store.fileURL
        // Prefer the user's JSON editor; TextEdit is the fallback. (If a hand edit breaks the
        // file, Snips keeps a copy before it ever saves over it.)
        if let editor = NSWorkspace.shared.urlForApplication(toOpen: url)
            ?? NSWorkspace.shared.urlForApplication(toOpen: .plainText) {
            NSWorkspace.shared.open([url], withApplicationAt: editor, configuration: NSWorkspace.OpenConfiguration())
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    @objc private func togglePause() {
        isPaused.toggle()
        engine.reset()
        if status == .active || status == .paused {
            status = isPaused ? .paused : .active
        }
        hud.show(isPaused ? "Snips paused" : "Snips is on")
    }

    @objc private func toggleOpenAtLogin() {
        setOpenAtLogin(SMAppService.mainApp.status != .enabled, reportErrors: true)
    }

    private func setOpenAtLogin(_ enabled: Bool, reportErrors: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
                if SMAppService.mainApp.status == .requiresApproval {
                    SMAppService.openSystemSettingsLoginItems()
                }
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            Self.log.error("Open at Login change failed: \(String(describing: error), privacy: .public)")
            if reportErrors {
                SnippetEditor.showError(
                    "Couldn't change Open at Login",
                    "Move Snips to your Applications folder and try again.\n\n\(error.localizedDescription)"
                )
            }
        }
    }

    @objc private func showHelp() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "How to use Snips"
        alert.informativeText = Self.helpText
        alert.runModal()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    // MARK: Onboarding

    static let helpText = """
    Type a trigger in any text field (a browser, Notes, Slack, a job application) and Snips replaces it.
        /linkedin  →  https://www.linkedin.com/in/you

    Save or change a snippet: at the start of an empty line or field, type
        /add linkedin https://www.linkedin.com/in/you
    and press Return.

    Delete one: /remove linkedin, then Return.

    If one name is the start of another (/fn and /fname), the shorter one expands when you type a space, punctuation, Tab or Return after it.

    Snippets are stored on this Mac in ~/Library/Application Support/Snips/snippets.json. Snips never records or sends what you type.
    """

    private func showWelcome() {
        NSApp.activate(ignoringOtherApps: true)
        let trusted = AXIsProcessTrusted()
        let alert = NSAlert()
        alert.messageText = "Welcome to Snips"
        alert.informativeText = Self.helpText + (trusted ? "" : "\n\nTo see what you type and insert snippets, Snips needs Accessibility access. Click Grant Access, then switch Snips on in System Settings.")
        alert.addButton(withTitle: trusted ? "Get Started" : "Grant Access…")
        if !trusted { alert.addButton(withTitle: "Later") }
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Open Snips at login"
        alert.suppressionButton?.state = .on

        let response = alert.runModal()
        if alert.suppressionButton?.state == .on {
            setOpenAtLogin(true, reportErrors: false)
        }
        if !trusted && response == .alertFirstButtonReturn {
            requestAccessibility()
        }
    }

    private func showPermissionAlert() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Snips needs Accessibility access"
        alert.informativeText = """
        Snips uses it to notice triggers like /linkedin and type the text for you. Snips never records or sends what you type.

        If Snips is already switched on in System Settings but this keeps appearing, remove Snips from the list with the − button and add it again.
        """
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Later")
        if alert.runModal() == .alertFirstButtonReturn {
            requestAccessibility()
        }
    }

    private func requestAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(options) {
            NSWorkspace.shared.open(Self.accessibilitySettingsURL)
        }
    }
}

enum DefaultsKey {
    static let hasLaunchedBefore = "hasLaunchedBefore"
}
