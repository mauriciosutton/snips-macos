import AppKit
import ApplicationServices
import SnipsCore

/// `SnipsSelfTest --browser /Applications/Google Chrome.app` runs the core checks in a real
/// Chromium-based browser. The browser runs as a separate instance with a throwaway profile,
/// so the user's own browser windows, tabs and data are untouched.
///
/// The test page mirrors its fields into the window title, which the test reads back.
/// Control-Option-1/2/3 clears the page and focuses the input, textarea or editable div.
@MainActor
final class BrowserTest {
    private let app: URL
    private let directory: URL
    private let store: SnippetStore
    private let keyboard: Keyboard
    private var browser: NSRunningApplication?

    private static let page = """
    <!doctype html><meta charset="utf-8"><title>{}</title>
    <style>body{font:14px Menlo,monospace} input,textarea,div{display:block;width:90%;margin:6px 0;font:inherit}
    div[contenteditable]{border:1px solid #999;min-height:40px;white-space:pre-wrap}</style>
    <input id="input" autocomplete="off" spellcheck="false" autofocus>
    <textarea id="textarea" rows="3" spellcheck="false"></textarea>
    <div id="editable" contenteditable="true" spellcheck="false"></div>
    <script>
    const ids = ['input', 'textarea', 'editable'];
    function report() {
      const values = {};
      for (const id of ids) {
        const el = document.getElementById(id);
        values[id] = el.isContentEditable ? el.innerText : el.value;
      }
      document.title = JSON.stringify(values);
    }
    document.addEventListener('keydown', (event) => {
      const index = ['Digit1', 'Digit2', 'Digit3'].indexOf(event.code);
      if (event.ctrlKey && event.altKey && index >= 0) {
        event.preventDefault();
        for (const id of ids) {
          const el = document.getElementById(id);
          if (el.isContentEditable) el.textContent = ''; else el.value = '';
        }
        document.getElementById(ids[index]).focus();
        report();
      }
    });
    setInterval(report, 30);
    report();
    </script>
    """

    init(app: URL, directory: URL, store: SnippetStore, keyboard: Keyboard) {
        self.app = app
        self.directory = directory
        self.store = store
        self.keyboard = keyboard
    }

    func cleanUp() {
        browser?.forceTerminate()
    }

    func run() async -> Bool {
        let pageURL = directory.appendingPathComponent("page.html")
        do {
            try Self.page.write(to: pageURL, atomically: true, encoding: .utf8)
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.createsNewApplicationInstance = true
            configuration.activates = true
            configuration.arguments = [
                "--user-data-dir=\(directory.appendingPathComponent("browser-profile").path)",
                "--no-first-run", "--no-default-browser-check", "--disable-sync",
                "--new-window", pageURL.absoluteString,
            ]
            let browser = try await NSWorkspace.shared.openApplication(at: app, configuration: configuration)
            self.browser = browser
            keyboard.targetPID = browser.processIdentifier
        } catch {
            print("FAIL: couldn't open \(app.path): \(error)")
            return false
        }

        // Wait for the page, then for the browser to be frontmost.
        var loaded = false
        for _ in 0..<80 {
            if values() != nil { loaded = true; break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        guard let browser else { return false }
        if !loaded {
            // Some browsers (Comet, Arc, …) insist on their own welcome screens in a new profile.
            // Any text field on those is still a real web <input>, so test against that.
            print("note: the test page didn't load; using a text field on \(app.lastPathComponent)'s own start page")
            return await runOnAnyField(browser)
        }
        for _ in 0..<50 where NSWorkspace.shared.frontmostApplication?.processIdentifier != browser.processIdentifier {
            browser.activate()
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        try? await Task.sleep(nanoseconds: 500_000_000)

        let linkedin = store.snippets["linkedin"]!
        let phone = store.snippets["ph"]!
        var tests: [(String, () async throws -> String?)] = []
        for (index, field) in ["input", "textarea", "editable"].enumerated() {
            tests.append(("\(field): expands a trigger", { [self] in
                try await focus(index)
                try await keyboard.type("/linkedin")
                return try await expect(field, linkedin)
            }))
            tests.append(("\(field): mid-sentence, prefix waits for space", { [self] in
                try await focus(index)
                try await keyboard.type("Call /ph or /fn now")
                return try await expect(field, "Call \(phone) or Test User now")
            }))
            tests.append(("\(field): /add saves, clears the line, then expands", { [self] in
                try await focus(index)
                try await keyboard.type("/add e1 test@example.com")
                try await keyboard.press(KeyClassifier.KeyCode.returnKey)
                if let problem = try await expect(field, "") { return "after /add: \(problem)" }
                guard store.snippets["e1"] == "test@example.com" else { return "e1 wasn't saved" }
                try await keyboard.type("/e1")
                return try await expect(field, "test@example.com")
            }))
            tests.append(("\(field): /remove deletes", { [self] in
                try await focus(index)
                try await keyboard.type("/remove e1")
                try await keyboard.press(KeyClassifier.KeyCode.returnKey)
                if let problem = try await expect(field, "") { return problem }
                return store.snippets["e1"] == nil ? nil : "e1 wasn't removed"
            }))
        }
        tests.append(("input: multi-line snippet is joined", { [self] in
            try await focus(0)
            try await keyboard.type("/addr")
            return try await expect("input", "1 Main St Springfield")
        }))
        tests.append(("textarea: multi-line snippet keeps its lines", { [self] in
            try await focus(1)
            try await keyboard.type("/addr")
            return try await expect("textarea", "1 Main St\nSpringfield")
        }))
        tests.append(("textarea: /add on the second line keeps the first", { [self] in
            try await focus(1)
            try await keyboard.type("Hello")
            try await keyboard.press(KeyClassifier.KeyCode.returnKey)
            try await keyboard.type("/add t2 yes")
            try await keyboard.press(KeyClassifier.KeyCode.returnKey)
            if let problem = try await expect("textarea", "Hello\n") { return problem }
            return store.snippets["t2"] == "yes" ? nil : "t2 wasn't saved"
        }))

        var failures = 0
        for (name, body) in tests {
            do {
                if let problem = try await body() {
                    failures += 1
                    print("FAIL: \(app.deletingPathExtension().lastPathComponent) \(name): \(problem)")
                } else {
                    print("PASS: \(app.deletingPathExtension().lastPathComponent) \(name)")
                }
            } catch {
                print("FAIL: \(name): \(error)")
                print("Stopped.")
                return false
            }
        }
        print(failures == 0
              ? "All \(tests.count) browser self-tests passed."
              : "\(failures) of \(tests.count) browser self-tests failed.")
        return failures == 0
    }

    // MARK: Fallback: any text field the browser shows

    private func runOnAnyField(_ browser: NSRunningApplication) async -> Bool {
        // The test needs to find the field before Snips would ask the browser to expose it.
        let application = AXUIElementCreateApplication(browser.processIdentifier)
        AXUIElementSetAttributeValue(application, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        var field: AXUIElement?
        for attempt in 0..<50 {
            field = findTextField(pid: browser.processIdentifier)
            if field != nil { break }
            // Step past a welcome screen that has no field yet.
            if attempt % 10 == 5 { pressButton(titled: "Get started", pid: browser.processIdentifier) }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        guard field != nil else {
            print("FAIL: no text field found in \(app.lastPathComponent).")
            return false
        }
        let pid = browser.processIdentifier
        for _ in 0..<50 where NSWorkspace.shared.frontmostApplication?.processIdentifier != browser.processIdentifier {
            browser.activate()
            try? await Task.sleep(nanoseconds: 100_000_000)
        }

        func fieldValue() -> String {
            // Whatever text field has focus now (pages may rebuild their fields).
            let systemWide = AXUIElementCreateSystemWide()
            var focused: CFTypeRef?
            guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
                  let element = focused, CFGetTypeID(element) == AXUIElementGetTypeID()
            else { return "" }
            var value: CFTypeRef?
            AXUIElementCopyAttributeValue(element as! AXUIElement, kAXValueAttribute as CFString, &value)
            return value as? String ?? ""
        }
        func clear() async throws {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
                browser.activate()
                try await Task.sleep(nanoseconds: 300_000_000)
            }
            guard let current = self.findTextField(pid: pid) else {
                throw TestFailure(description: "the browser's text field went away")
            }
            AXUIElementSetAttributeValue(current, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(current, kAXValueAttribute as CFString, "" as CFString)
            try await Task.sleep(nanoseconds: 200_000_000)
            // ⌘→: caret to the end; like a click, it tells Snips to start a fresh line.
            try await keyboard.press(KeyClassifier.KeyCode.rightArrow, flags: .maskCommand)
            for _ in 0..<20 where fieldValue() != "" { try await Task.sleep(nanoseconds: 50_000_000) }
            guard fieldValue() == "" else { throw TestFailure(description: "couldn't clear the browser's text field") }
        }
        func expect(_ expected: String) async throws -> String? {
            var actual = ""
            for _ in 0..<60 {
                actual = fieldValue()
                if actual == expected { return nil }
                try await Task.sleep(nanoseconds: 25_000_000)
            }
            return "expected \(expected.debugDescription), got \(actual.debugDescription)"
        }

        let linkedin = store.snippets["linkedin"]!
        let phone = store.snippets["ph"]!
        let tests: [(String, () async throws -> String?)] = [
            ("expands a trigger", {
                try await clear()
                try await self.keyboard.type("/linkedin")
                return try await expect(linkedin)
            }),
            ("mid-sentence, prefix waits for space", {
                try await clear()
                try await self.keyboard.type("Call /ph or /fn now")
                return try await expect("Call \(phone) or Test User now")
            }),
            ("multi-line snippet is joined in a single-line field", {
                try await clear()
                try await self.keyboard.type("/addr")
                return try await expect("1 Main St Springfield")
            }),
            ("/add saves, clears the line, then expands", {
                try await clear()
                try await self.keyboard.type("/add e1 test@example.com")
                try await self.keyboard.press(KeyClassifier.KeyCode.returnKey)
                if let problem = try await expect("") { return "after /add: \(problem)" }
                guard self.store.snippets["e1"] == "test@example.com" else { return "e1 wasn't saved" }
                try await self.keyboard.type("/e1")
                return try await expect("test@example.com")
            }),
            ("/remove deletes", {
                try await clear()
                try await self.keyboard.type("/remove e1")
                try await self.keyboard.press(KeyClassifier.KeyCode.returnKey)
                if let problem = try await expect("") { return problem }
                return self.store.snippets["e1"] == nil ? nil : "e1 wasn't removed"
            }),
        ]

        var failures = 0
        let label = app.deletingPathExtension().lastPathComponent
        for (name, body) in tests {
            do {
                if let problem = try await body() {
                    failures += 1
                    print("FAIL: \(label) input: \(name): \(problem)")
                } else {
                    print("PASS: \(label) input: \(name)")
                }
            } catch {
                print("FAIL: \(name): \(error)")
                return false
            }
        }
        print(failures == 0 ? "All \(tests.count) browser self-tests passed." : "\(failures) of \(tests.count) browser self-tests failed.")
        return failures == 0
    }

    private func pressButton(titled title: String, pid: pid_t) {
        func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
            var value: CFTypeRef?
            AXUIElementCopyAttributeValue(element, name as CFString, &value)
            return value
        }
        func search(_ element: AXUIElement, depth: Int) -> AXUIElement? {
            if depth > 30 { return nil }
            if (attribute(element, kAXRoleAttribute) as? String) == "AXButton",
               ((attribute(element, kAXTitleAttribute) as? String) ?? "").contains(title) {
                return element
            }
            for child in (attribute(element, kAXChildrenAttribute) as? [AXUIElement]) ?? [] {
                if let found = search(child, depth: depth + 1) { return found }
            }
            return nil
        }
        let application = AXUIElementCreateApplication(pid)
        for window in (attribute(application, kAXWindowsAttribute) as? [AXUIElement]) ?? [] {
            if let button = search(window, depth: 0) {
                AXUIElementPerformAction(button, kAXPressAction as CFString)
                return
            }
        }
    }

    private func findTextField(pid: pid_t) -> AXUIElement? {
        func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
            var value: CFTypeRef?
            AXUIElementCopyAttributeValue(element, name as CFString, &value)
            return value
        }
        func search(_ element: AXUIElement, depth: Int) -> AXUIElement? {
            if depth > 30 { return nil }
            if (attribute(element, kAXRoleAttribute) as? String) == "AXTextField" { return element }
            for child in (attribute(element, kAXChildrenAttribute) as? [AXUIElement]) ?? [] {
                if let found = search(child, depth: depth + 1) { return found }
            }
            return nil
        }
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 0.5)
        for window in (attribute(application, kAXWindowsAttribute) as? [AXUIElement]) ?? [] {
            if let field = search(window, depth: 0) { return field }
        }
        return nil
    }

    /// Control-Option-digit: the page clears every field and focuses one.
    private func focus(_ index: Int) async throws {
        let digit = try keyboard.stroke(Character(String(index + 1)))
        try await keyboard.press(digit.keyCode, flags: [.maskControl, .maskAlternate])
        try await Task.sleep(nanoseconds: 150_000_000)
    }

    private func expect(_ field: String, _ expected: String) async throws -> String? {
        var actual = ""
        for _ in 0..<60 {
            if var text = values()?[field] {
                if field == "editable" {
                    text = text.replacingOccurrences(of: "\u{00A0}", with: " ")
                    while text.hasSuffix("\n") { text.removeLast() }
                }
                actual = text
                if actual == expected { return nil }
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        return "expected \(expected.debugDescription), got \(actual.debugDescription)"
    }

    /// The page's field values, read from the browser window's title.
    private func values() -> [String: String]? {
        guard let pid = browser?.processIdentifier else { return nil }
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 0.5)
        var windows: CFTypeRef?
        guard AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &windows) == .success,
              let list = windows as? [AXUIElement]
        else { return nil }
        for window in list {
            var title: CFTypeRef?
            guard AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &title) == .success,
                  let text = title as? String,
                  let start = text.firstIndex(of: "{"),
                  let end = text.lastIndex(of: "}")
            else { continue }
            if let values = try? JSONDecoder().decode([String: String].self, from: Data(text[start...end].utf8)) {
                return values
            }
        }
        return nil
    }
}
