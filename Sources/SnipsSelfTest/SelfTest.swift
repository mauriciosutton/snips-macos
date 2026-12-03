import AppKit
import SnipsApp
import SnipsCore

// End-to-end test. Runs the real Snips engine and event tap against SnipsTestTarget, a separate
// app with native and web text fields, by posting real keystrokes through the system event
// stream. Uses a temporary snippets file; never touches the user's snippets or clipboard.
//
// Needs Accessibility access for the process that runs it (your terminal), and Snips must not
// be running. Don't type or click while it runs; it stops if the test window loses focus.
//
//   swift build && .build/debug/SnipsSelfTest

@main
enum SelfTestMain {
    @MainActor
    static func main() {
        setvbuf(stdout, nil, _IOLBF, 0)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = SelfTestDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class SelfTestDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { @MainActor in
            let test = SelfTest()
            let passed = await test.run()
            test.cleanUp()
            exit(passed ? 0 : 1)
        }
    }
}

struct TestFailure: Error, CustomStringConvertible {
    let description: String
}

/// The test target app, driven over its stdin/stdout.
@MainActor
final class TargetProcess {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var pending = Data()
    private var lines: [String] = []
    private var waiter: (id: Int, continuation: CheckedContinuation<String?, Never>)?
    private var nextWaiterID = 0

    var pid: pid_t { process.processIdentifier }

    init(executable: URL) throws {
        process.executableURL = executable
        process.standardInput = input
        process.standardOutput = output
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.received(data) }
            }
        }
        try process.run()
    }

    private func received(_ data: Data) {
        pending.append(data)
        while let newline = pending.firstIndex(of: 0x0A) {
            let line = String(decoding: pending[pending.startIndex..<newline], as: UTF8.self)
            pending.removeSubrange(pending.startIndex...newline)
            if let waiter {
                self.waiter = nil
                waiter.continuation.resume(returning: line)
            } else {
                lines.append(line)
            }
        }
    }

    func nextLine(timeout: TimeInterval = 10) async -> String? {
        if !lines.isEmpty { return lines.removeFirst() }
        if let previous = waiter {
            // Only one reply is awaited at a time; never leave an earlier caller hanging.
            waiter = nil
            previous.continuation.resume(returning: nil)
        }
        nextWaiterID += 1
        let id = nextWaiterID
        return await withCheckedContinuation { continuation in
            waiter = (id, continuation)
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, let waiter = self.waiter, waiter.id == id else { return }
                    self.waiter = nil
                    waiter.continuation.resume(returning: nil)
                }
            }
        }
    }

    func send(_ command: String) async throws -> String {
        input.fileHandleForWriting.write(Data((command + "\n").utf8))
        guard let reply = await nextLine() else {
            throw TestFailure(description: "the test window didn't answer \(command.debugDescription)")
        }
        return reply
    }

    func terminate() {
        output.fileHandleForReading.readabilityHandler = nil
        if process.isRunning { process.terminate() }
    }
}

@MainActor
final class SelfTest {
    private typealias Code = KeyClassifier.KeyCode

    private let directory: URL
    private let store: SnippetStore
    private let controller: AppController
    private let keyboard = Keyboard()
    /// How Snips decided each command Return during the current test (printed on failure).
    private var decisions: [String] = []
    private var target: TargetProcess?
    private var browser: BrowserTest?

    private let linkedin = "https://www.linkedin.com/in/self-test"
    private let phone = "+1 (555) 010-0000"

    init() {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("snips-self-test-\(UUID().uuidString)", isDirectory: true)
        store = SnippetStore(fileURL: directory.appendingPathComponent("snippets.json"))
        controller = AppController(store: store)
    }

    func cleanUp() {
        target?.terminate()
        browser?.cleanUp()
        controller.stop()
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: Running

    func run() async -> Bool {
        if let other = NSRunningApplication.runningApplications(withBundleIdentifier: AppInfo.bundleIdentifier).first {
            print("FAIL: Snips is running (pid \(other.processIdentifier)). Quit it first; its event tap would also expand the test's typing.")
            return false
        }
        guard AXIsProcessTrusted() else {
            print("FAIL: this process doesn't have Accessibility access (grant it to your terminal app).")
            return false
        }
        // Real typing or clicking during the test mixes with its keystrokes, so wait for quiet.
        // SNIPS_SELFTEST_IDLE / SNIPS_SELFTEST_IDLE_TIMEOUT (seconds) adjust how long.
        let environment = ProcessInfo.processInfo.environment
        let idle = environment["SNIPS_SELFTEST_IDLE"].flatMap(Double.init) ?? 3
        let idleTimeout = environment["SNIPS_SELFTEST_IDLE_TIMEOUT"].flatMap(Double.init) ?? 120
        guard await waitForIdleInput(seconds: idle, timeout: idleTimeout) else {
            print("FAIL: the keyboard or mouse kept being used. Run the self-test when the Mac is idle.")
            return false
        }

        do {
            try store.set(name: "linkedin", text: linkedin)
            try store.set(name: "ph", text: phone)
            try store.set(name: "fn", text: "Test User")
            try store.set(name: "fname", text: "Test")
            try store.set(name: "addr", text: "1 Main St\nSpringfield")
            try store.set(name: "hi", text: "Hi 👋🏽 café, naïve ☕️")
            try store.set(name: "long", text: String(repeating: "0123456789", count: 30))
        } catch {
            print("FAIL: couldn't create test snippets: \(error)")
            return false
        }

        controller.onCommandDecision = { [weak self] decision in self?.decisions.append(decision) }
        controller.start(interactive: false)
        guard controller.status == .active else {
            print("FAIL: the event tap didn't start (status \(controller.status)).")
            return false
        }

        if let index = CommandLine.arguments.firstIndex(of: "--browser"), index + 1 < CommandLine.arguments.count {
            let browser = BrowserTest(
                app: URL(fileURLWithPath: CommandLine.arguments[index + 1]),
                directory: directory,
                store: store,
                keyboard: keyboard
            )
            self.browser = browser
            return await browser.run()
        }

        let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        let targetURL = executable.deletingLastPathComponent().appendingPathComponent("SnipsTestTarget")
        do {
            let target = try TargetProcess(executable: targetURL)
            self.target = target
            keyboard.targetPID = target.pid
            guard await target.nextLine(timeout: 20) == "ready" else {
                print("FAIL: the test window didn't open.")
                return false
            }
        } catch {
            print("FAIL: couldn't start \(targetURL.path): \(error)")
            return false
        }

        var tests = makeTests()
        // SNIPS_SELFTEST_ONLY=text runs only the tests whose names contain that text.
        if let only = ProcessInfo.processInfo.environment["SNIPS_SELFTEST_ONLY"], !only.isEmpty {
            tests = tests.filter { $0.0.localizedCaseInsensitiveContains(only) }
            guard !tests.isEmpty else {
                print("FAIL: no self-test name contains \(only.debugDescription).")
                return false
            }
        }
        var failures = 0
        for (name, body) in tests {
            decisions.removeAll()
            do {
                if let problem = try await body() {
                    failures += 1
                    print("FAIL: \(name): \(problem)")
                    for decision in decisions { print("      Snips decided: \(decision)") }
                } else {
                    print("PASS: \(name)")
                }
            } catch {
                print("FAIL: \(name): \(error)")
                print("Stopped.")
                return false
            }
        }
        print(failures == 0
              ? "All \(tests.count) self-tests passed."
              : "\(failures) of \(tests.count) self-tests failed.")
        return failures == 0
    }

    private func makeTests() -> [(String, () async throws -> String?)] {
        var tests: [(String, () async throws -> String?)] = []
        func test(_ name: String, _ body: @escaping () async throws -> String?) {
            tests.append((name, body))
        }

        for field in ["native-text", "native-field", "web-input", "web-textarea", "web-editable"] {
            test("\(field): expands a trigger") { [self] in
                try await focus(field)
                try await keyboard.type("/linkedin")
                return try await expect(field, linkedin)
            }
            test("\(field): mid-sentence, prefix waits for space") { [self] in
                try await focus(field)
                try await keyboard.type("Call /ph or /fn now")
                return try await expect(field, "Call \(phone) or Test User now")
            }
            test("\(field): /add saves, clears the line, then expands") { [self] in
                try await focus(field)
                try await keyboard.type("/add e1 test@example.com")
                try await keyboard.press(Code.returnKey)
                if let problem = try await expect(field, "") { return "after /add: \(problem)" }
                guard store.snippets["e1"] == "test@example.com" else { return "e1 wasn't saved" }
                try await keyboard.type("/e1")
                return try await expect(field, "test@example.com")
            }
            test("\(field): /remove deletes") { [self] in
                try await focus(field)
                try await keyboard.type("/remove e1")
                try await keyboard.press(Code.returnKey)
                if let problem = try await expect(field, "") { return problem }
                return store.snippets["e1"] == nil ? nil : "e1 wasn't removed"
            }
        }

        for field in ["native-field", "web-input"] {
            test("\(field): multi-line snippet is joined in a single-line field") { [self] in
                try await focus(field)
                try await keyboard.type("/addr")
                return try await expect(field, "1 Main St Springfield")
            }
        }
        for field in ["native-text", "web-textarea"] {
            test("\(field): multi-line snippet keeps its lines") { [self] in
                try await focus(field)
                try await keyboard.type("/addr")
                return try await expect(field, "1 Main St\nSpringfield")
            }
        }

        test("web-editable: multi-line snippet (lines kept if it reports as a text area)") { [self] in
            try await focus("web-editable")
            try await keyboard.type("/addr")
            let accepted = ["1 Main St\nSpringfield", "1 Main St Springfield"]
            var shown = ""
            for _ in 0..<60 {
                shown = try await value("web-editable")
                if accepted.contains(shown) { return nil }
                try await Task.sleep(nanoseconds: 25_000_000)
            }
            return "got \(shown.debugDescription)"
        }
        test("native-text: capitalised trigger") { [self] in
            try await focus("native-text")
            try await keyboard.type("/LinkedIn")
            return try await expect("native-text", linkedin)
        }
        test("native-text: longer trigger with shared prefix") { [self] in
            try await focus("native-text")
            try await keyboard.type("/fname")
            return try await expect("native-text", "Test")
        }
        test("native-text: prefix trigger expands on Tab") { [self] in
            try await focus("native-text")
            try await keyboard.type("/fn")
            try await keyboard.press(Code.tab)
            return try await expect("native-text", "Test User\t")
        }
        test("native-text: trigger inside a word is ignored") { [self] in
            try await focus("native-text")
            try await keyboard.type("and/ph")
            return try await expect("native-text", "and/ph")
        }
        test("native-text: backspace is tracked") { [self] in
            try await focus("native-text")
            try await keyboard.type("/pj")
            try await keyboard.press(Code.delete)
            try await keyboard.type("h")
            return try await expect("native-text", phone)
        }
        test("native-text: emoji and accents") { [self] in
            try await focus("native-text")
            try await keyboard.type("/hi")
            return try await expect("native-text", "Hi 👋🏽 café, naïve ☕️")
        }
        test("native-text: long snippet") { [self] in
            try await focus("native-text")
            try await keyboard.type("/long")
            return try await expect("native-text", String(repeating: "0123456789", count: 30))
        }
        test("native-text: bad /add keeps the text; second Return types a line break") { [self] in
            try await focus("native-text")
            try await keyboard.type("/add oops")
            try await keyboard.press(Code.returnKey)
            if let problem = try await expect("native-text", "/add oops") { return problem }
            try await keyboard.press(Code.returnKey)
            return try await expect("native-text", "/add oops\n")
        }
        test("native-text: /add after existing text on the line is not a command") { [self] in
            try await focus("native-text", "Hello")
            try await keyboard.type("/add zz yes")
            try await keyboard.press(Code.returnKey)
            if let problem = try await expect("native-text", "Hello/add zz yes\n") { return problem }
            return store.snippets["zz"] == nil ? nil : "zz was saved"
        }
        test("native-text: /add on a new line keeps the line above") { [self] in
            try await focus("native-text", "Meeting notes for Friday\n")
            try await keyboard.type("/add t1 yes")
            try await keyboard.press(Code.returnKey)
            if let problem = try await expect("native-text", "Meeting notes for Friday\n") { return problem }
            return store.snippets["t1"] == "yes" ? nil : "t1 wasn't saved"
        }
        test("native-text: ⌘V inside /add saves what the field shows") { [self] in
            try await focus("native-text")
            try await keyboard.type("/add pasted ")
            try await keyboard.press(keyboard.stroke("v").keyCode, flags: .maskCommand)
            try await keyboard.press(Code.returnKey)
            if let problem = try await expect("native-text", "") { return problem }
            let saved = store.snippets["pasted"] ?? "nothing"
            return saved == "https://example.com/pasted" ? nil : "saved \(saved.debugDescription)"
        }
        test("native-text: ⌘V of a multi-line cover letter inside /add saves all of it") { [self] in
            let letter = "Dear Hiring Manager,\n\nI'm excited to apply.\n\nSincerely,\nJane"
            guard try await target!.send("paste-text \(json(letter))") == "ok" else { return "couldn't set paste text" }
            try await focus("native-text", "Notes from today\n")
            try await keyboard.type("/add cover ")
            try await keyboard.press(keyboard.stroke("v").keyCode, flags: .maskCommand)
            try await keyboard.press(Code.returnKey)
            let problem = try await expect("native-text", "Notes from today\n")
            _ = try await target!.send("paste-text \(json("https://example.com/pasted"))")
            if let problem { return problem }
            let saved = store.snippets["cover"] ?? "nothing"
            return saved == letter ? nil : "saved \(saved.debugDescription)"
        }
        test("native-text: fixing a typo with arrow keys, then Return at the end, runs /add") { [self] in
            try await focus("native-text")
            try await keyboard.type("/add fixd 555-12x")
            try await keyboard.press(Code.leftArrow)
            try await keyboard.press(Code.delete)
            try await keyboard.type("3")
            try await keyboard.press(Code.rightArrow, flags: .maskCommand)
            try await keyboard.press(Code.returnKey)
            if let problem = try await expect("native-text", "") { return problem }
            let saved = store.snippets["fixd"] ?? "nothing"
            return saved == "555-13x" ? nil : "saved \(saved.debugDescription)"
        }
        test("native-text: Return with the cursor mid-command is refused") { [self] in
            try await focus("native-text")
            try await keyboard.type("/add midc abc")
            try await keyboard.press(Code.leftArrow)
            try await keyboard.press(Code.returnKey)
            if let problem = try await expectRefusal(CommandResolver.notAtEndMessage) { return problem }
            if let problem = try await expect("native-text", "/add midc abc") { return problem }
            return store.snippets["midc"] == nil ? nil : "midc was saved"
        }
        test("native-text: Shift-Return inside /add makes a multi-line snippet") { [self] in
            try await focus("native-text")
            try await keyboard.type("/add sig2 Best,")
            try await keyboard.press(Code.returnKey, flags: .maskShift)
            try await keyboard.type("Jane")
            try await keyboard.press(Code.returnKey)
            if let problem = try await expect("native-text", "") { return problem }
            let saved = store.snippets["sig2"] ?? "nothing"
            return ["Best,\nJane", "Best,\u{2028}Jane"].contains(saved) ? nil : "saved \(saved.debugDescription)"
        }
        test("native-text: Return below an unfinished /add is refused and deletes nothing") { [self] in
            try await focus("native-text", "Line A\n\nLine B paragraph")
            _ = try await target!.send("caret 7")
            try await keyboard.type("/add cov4 ")
            try await Task.sleep(nanoseconds: 200_000_000)                    // Snips notes what follows
            try await keyboard.press(Code.downArrow, flags: .maskCommand)   // to the end, like a click
            try await keyboard.press(Code.returnKey)
            if let problem = try await expectRefusal(CommandResolver.notOnCommandLineMessage) { return problem }
            if let problem = try await expect("native-text", "Line A\n/add cov4 \nLine B paragraph") { return problem }
            return store.snippets["cov4"] == nil ? nil : "the paragraph was saved as /cov4"
        }
        test("native-text: a Return in another field keeps /add pending") { [self] in
            try await focus("native-text")
            try await keyboard.type("/add pend ")
            _ = try await target!.send("switch native-field")
            try await keyboard.press(Code.rightArrow, flags: .maskCommand)
            try await keyboard.type("abc")
            try await keyboard.press(Code.returnKey)                         // Return elsewhere
            if let problem = try await expect("native-field", "abc") { return "other field: \(problem)" }
            _ = try await target!.send("switch native-text")
            try await keyboard.press(Code.rightArrow, flags: .maskCommand)
            try await keyboard.press(keyboard.stroke("v").keyCode, flags: .maskCommand)
            try await keyboard.press(Code.returnKey)
            if let problem = try await expect("native-text", "") { return problem }
            let saved = store.snippets["pend"] ?? "nothing"
            return saved == "https://example.com/pasted" ? nil : "saved \(saved.debugDescription)"
        }
        test("native-text: an abandoned /add doesn't affect Return elsewhere") { [self] in
            try await focus("native-text")
            try await keyboard.type("/add co")
            try await focus("native-text")          // clears the field and moves the caret
            try await keyboard.type("hello")
            try await keyboard.press(Code.returnKey)
            return try await expect("native-text", "hello\n")
        }
        test("native-text: Return inside a pasted letter is refused and changes nothing") { [self] in
            let letter = "Dear Hiring Manager,\nI'd love to hear from you.\nJane"
            guard try await target!.send("paste-text \(json(letter))") == "ok" else { return "couldn't set paste text" }
            try await focus("native-text")
            try await keyboard.type("/add cov6 ")
            try await Task.sleep(nanoseconds: 200_000_000)                    // Snips notes what follows
            try await keyboard.press(keyboard.stroke("v").keyCode, flags: .maskCommand)
            try await keyboard.press(Code.upArrow)                             // into the letter
            try await keyboard.press(Code.rightArrow, flags: .maskCommand)     // end of that line
            try await keyboard.press(Code.returnKey)
            var problem = try await expectRefusal(CommandResolver.notAtEndMessage)
            if problem == nil { problem = try await expect("native-text", "/add cov6 \(letter)") }
            _ = try await target!.send("paste-text \(json("https://example.com/pasted"))")
            if let problem { return problem }
            return store.snippets["cov6"] == nil ? nil : "a cut-short letter was saved"
        }
        test("native-text: held key (accent menu) saves what the field shows") { [self] in
            try await focus("native-text")
            try await keyboard.type("/add city Bogot")
            try await keyboard.hold("a", repeats: 8)
            try await keyboard.type("2")
            let shown = try await value("native-text")
            try await keyboard.press(Code.returnKey)
            if let problem = try await expect("native-text", "") { return problem }
            let expected = String(shown.dropFirst("/add city ".count))
            let saved = store.snippets["city"] ?? "nothing"
            return saved == expected ? nil : "field showed \(shown.debugDescription) but saved \(saved.debugDescription)"
        }
        if let e = keyboard.translator.keyStroke(for: "e"), keyboard.isDeadKey(e.keyCode) {
            test("native-text: dead-key accent before a trigger") { [self] in
                try await focus("native-text")
                try await keyboard.press(e.keyCode, flags: .maskAlternate)
                try await keyboard.press(e.keyCode)
                try await keyboard.type(" /ph")
                return try await expect("native-text", "é \(phone)")
            }
        }

        test("web-textarea: /add on the second line keeps the first") { [self] in
            try await focus("web-textarea", "Hello\n")
            try await keyboard.type("/add t2 yes")
            try await keyboard.press(Code.returnKey)
            if let problem = try await expect("web-textarea", "Hello\n") { return problem }
            return store.snippets["t2"] == "yes" ? nil : "t2 wasn't saved"
        }
        test("web-short (maxlength): truncated command deletes nothing extra") { [self] in
            try await focus("web-short", "keep ")
            try await keyboard.type("/add x 1234567")
            try await keyboard.press(Code.returnKey)
            if let problem = try await expect("web-short", "keep /add x ") { return problem }
            return store.snippets["x"] == nil ? nil : "x was saved"
        }
        test("web-short (maxlength): a command the field cut short is refused") { [self] in
            try await focus("web-short")
            try await keyboard.type("/add phone 12345678")
            try await keyboard.press(Code.returnKey)
            if let problem = try await expect("web-short", "/add phone 1") { return problem }
            return store.snippets["phone"] == nil ? nil : "a cut-off phone number was saved"
        }
        test("native-table: never sends Backspace to a list") { [self] in
            try await focus("native-table")
            try await keyboard.type("/ph")
            try await Task.sleep(nanoseconds: 300_000_000)
            let count = try await target!.send("backspaces")
            return count == "0" ? nil : "the table received \(count) Backspace presses"
        }
        return tests
    }

    private func waitForIdleInput(seconds: Double, timeout: TimeInterval) async -> Bool {
        let anyInput = CGEventType(rawValue: ~0)!
        let deadline = Date().addingTimeInterval(timeout)
        var announced = false
        while Date() < deadline {
            if CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: anyInput) >= seconds { return true }
            if !announced {
                print("Waiting for the keyboard and mouse to be idle for \(Int(seconds)) seconds…")
                announced = true
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return false
    }

    // MARK: Driving the target

    private func focus(_ field: String, _ initial: String = "") async throws {
        let reply = try await target!.send("focus \(field) \(json(initial))")
        guard reply == "ok" else { throw TestFailure(description: "couldn't focus \(field): \(reply)") }
        for _ in 0..<100 where NSWorkspace.shared.frontmostApplication?.processIdentifier != target!.pid {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try await Task.sleep(nanoseconds: 80_000_000)
        // ⌘→ moves the caret to the end of the line and, like a click, tells Snips to start fresh.
        try await keyboard.press(Code.rightArrow, flags: .maskCommand)
        try await Task.sleep(nanoseconds: 40_000_000)
    }

    private func value(_ field: String) async throws -> String {
        let reply = try await target!.send("value \(field)")
        guard let text = try? JSONDecoder().decode(String.self, from: Data(reply.utf8)) else {
            throw TestFailure(description: "bad reply \(reply.debugDescription)")
        }
        // Editable web content uses non-breaking spaces and may keep a trailing line break.
        guard field == "web-editable" else { return text }
        var normalized = text.replacingOccurrences(of: "\u{00A0}", with: " ")
        while normalized.hasSuffix("\n") { normalized.removeLast() }
        return normalized
    }

    /// Waits for Snips to decide a command Return, and checks it was refused with `message`.
    private func expectRefusal(_ message: String) async throws -> String? {
        for _ in 0..<80 where decisions.isEmpty {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        guard let decision = decisions.last else { return "Snips never decided the Return" }
        return decision.hasPrefix("reject: \(message)") ? nil : "decided \(decision)"
    }

    /// Polls until the field shows `expected`. Returns nil on success, else what went wrong.
    private func expect(_ field: String, _ expected: String) async throws -> String? {
        var actual = ""
        for _ in 0..<60 {
            actual = try await value(field)
            if actual == expected { return nil }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        return "expected \(expected.debugDescription), got \(actual.debugDescription)"
    }

    private func json(_ string: String) -> String {
        String(data: try! JSONEncoder().encode(string), encoding: .utf8)!
    }

}

/// Posts real keystrokes through the system event stream, but only while `targetPID` is the
/// frontmost app, so a stray click can't send test typing somewhere else.
@MainActor
final class Keyboard {
    let translator = LayoutTranslator()
    private let keySource = CGEventSource(stateID: .hidSystemState)
    var targetPID: pid_t = 0

    func isDeadKey(_ keyCode: UInt16) -> Bool {
        translator.clearDeadKey()
        defer { translator.clearDeadKey() }
        if case .deadKey = translator.translate(keyCode: keyCode, flags: .maskAlternate) { return true }
        return false
    }

    func stroke(_ character: Character) throws -> (keyCode: UInt16, shift: Bool) {
        guard let stroke = translator.keyStroke(for: character) else {
            throw TestFailure(description: "no key types \(character.debugDescription) on this keyboard layout")
        }
        return stroke
    }

    func type(_ text: String) async throws {
        for character in text {
            let key = try stroke(character)
            try await press(key.keyCode, flags: key.shift ? .maskShift : [], character: character)
        }
    }

    func press(
        _ keyCode: UInt16,
        flags: CGEventFlags = [],
        character: Character? = nil,
        autorepeat: Bool = false,
        keyUp: Bool = true
    ) async throws {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID else {
            throw TestFailure(description: "the test window lost focus; stopping so keystrokes don't go elsewhere")
        }
        for keyDown in keyUp ? [true, false] : [true] {
            guard let event = CGEvent(keyboardEventSource: keySource, virtualKey: keyCode, keyDown: keyDown) else { continue }
            event.flags = flags
            if autorepeat { event.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
            if let character {
                let units = Array(String(character).utf16)
                event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            }
            event.post(tap: .cghidEventTap)
        }
        try await Task.sleep(nanoseconds: 15_000_000)
    }

    /// Holds a key down long enough for auto-repeat (or the accent menu, if it's on).
    func hold(_ character: Character, repeats: Int) async throws {
        let key = try stroke(character)
        try await press(key.keyCode, character: character, keyUp: false)
        try await Task.sleep(nanoseconds: 400_000_000)
        for _ in 0..<repeats {
            try await press(key.keyCode, character: character, autorepeat: true, keyUp: false)
            try await Task.sleep(nanoseconds: 35_000_000)
        }
        guard let up = CGEvent(keyboardEventSource: keySource, virtualKey: key.keyCode, keyDown: false) else { return }
        up.post(tap: .cghidEventTap)
        try await Task.sleep(nanoseconds: 150_000_000)
    }
}
