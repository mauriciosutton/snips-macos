import AppKit
import WebKit

// A window of text fields for the self-test to type into. Driven over stdin/stdout, one
// command per line:
//   focus <field> <initial text as JSON>   → "ok" once the field has focus, caret at the end
//   value <field>                          → the field's text, as JSON
//   backspaces                             → how many Backspace presses the table received
//   paste-text <text as JSON>              → what ⌘V inserts into native-text from now on
//   switch <field>                         → focus a native field without clearing anything
//   caret <offset>                         → put native-text's caret at a UTF-16 offset
// Fields: native-field, native-text, native-table, web-input, web-short (maxlength 12),
// web-textarea, web-editable.

/// Pasting inserts a fixed string, so the test can exercise ⌘V without touching the clipboard.
final class TestTextView: NSTextView {
    @MainActor static var pastedText = "https://example.com/pasted"
    override func paste(_ sender: Any?) {
        insertText(Self.pastedText, replacementRange: selectedRange())
    }
}

final class CountingTableView: NSTableView {
    var backspaces = 0
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 51 { backspaces += 1 }
        super.keyDown(with: event)
    }
}

@MainActor
final class Target: NSObject, NSApplicationDelegate, NSTableViewDataSource, WKNavigationDelegate {
    private let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 560, height: 520),
        styleMask: [.titled],
        backing: .buffered,
        defer: false
    )
    private let field = NSTextField(string: "")
    private let textView: TestTextView
    private let textScroll: NSScrollView
    private let table = CountingTableView()
    private let webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
    private var webReady = false
    private var pendingReady = true

    private static let html = """
    <!doctype html><meta charset="utf-8">
    <style>
      body { font: 13px Menlo, monospace; margin: 6px; }
      input, textarea, div[contenteditable] { display: block; width: 95%; margin: 4px 0; font: inherit; }
      div[contenteditable] { border: 1px solid #999; min-height: 36px; white-space: pre-wrap; }
    </style>
    <input id="web-input" autocomplete="off" spellcheck="false">
    <input id="web-short" maxlength="12" autocomplete="off" spellcheck="false">
    <textarea id="web-textarea" rows="3" spellcheck="false"></textarea>
    <div id="web-editable" contenteditable="true" spellcheck="false"></div>
    """

    override init() {
        let scroll = TestTextView.scrollableTextView()
        let plain = TestTextView(frame: scroll.contentView.bounds)
        plain.autoresizingMask = [.width]
        plain.isVerticallyResizable = true
        plain.textContainer?.widthTracksTextView = true
        scroll.documentView = plain
        textScroll = scroll
        textView = plain
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        window.title = "Snips self-test: please don't type or click"
        for view in [textView] {
            view.isRichText = false
            view.isAutomaticQuoteSubstitutionEnabled = false
            view.isAutomaticDashSubstitutionEnabled = false
            view.isAutomaticTextReplacementEnabled = false
            view.isAutomaticSpellingCorrectionEnabled = false
            view.isContinuousSpellCheckingEnabled = false
            view.isAutomaticTextCompletionEnabled = false
            view.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        }

        let column = NSTableColumn(identifier: .init("name"))
        column.width = 500
        table.addTableColumn(column)
        table.headerView = nil
        table.dataSource = self
        let tableScroll = NSScrollView()
        tableScroll.documentView = table
        tableScroll.hasVerticalScroller = true

        webView.navigationDelegate = self
        webView.loadHTMLString(Self.html, baseURL: nil)

        let stack = NSStackView(views: [field, textScroll, tableScroll, webView])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.distribution = .fill
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        for view in [field, textScroll, tableScroll, webView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            view.widthAnchor.constraint(equalToConstant: 540).isActive = true
        }
        textScroll.heightAnchor.constraint(equalToConstant: 90).isActive = true
        tableScroll.heightAnchor.constraint(equalToConstant: 60).isActive = true
        webView.heightAnchor.constraint(equalToConstant: 230).isActive = true
        window.contentView = stack
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        Thread.detachNewThread {
            while let line = readLine() {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self.handle(line) }
                }
            }
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        webReady = true
        if pendingReady {
            pendingReady = false
            reply("ready")
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { 3 }
    func tableView(_ tableView: NSTableView, objectValueFor column: NSTableColumn?, row: Int) -> Any? {
        "Message \(row + 1)"
    }

    private func reply(_ text: String) {
        print(text)
        fflush(stdout)
    }

    private func json(_ string: String) -> String {
        let data = try! JSONEncoder().encode(string)
        return String(data: data, encoding: .utf8)!
    }

    private func handle(_ line: String) {
        let parts = line.split(separator: " ", maxSplits: 2).map(String.init)
        guard let command = parts.first else { return }
        switch command {
        case "focus":
            let initial = parts.count > 2
                ? (try? JSONDecoder().decode(String.self, from: Data(parts[2].utf8))) ?? ""
                : ""
            focus(parts[1], initial: initial)
        case "value":
            value(parts[1])
        case "backspaces":
            reply(String(table.backspaces))
        case "switch":
            NSApp.activate(ignoringOtherApps: true)
            switch parts[1] {
            case "native-field":
                window.makeFirstResponder(field)
                field.currentEditor()?.selectedRange = NSRange(location: (field.stringValue as NSString).length, length: 0)
            default:
                window.makeFirstResponder(textView)
                textView.setSelectedRange(NSRange(location: (textView.string as NSString).length, length: 0))
            }
            reply("ok")
        case "caret":
            textView.setSelectedRange(NSRange(location: Int(parts[1]) ?? 0, length: 0))
            reply("ok")
        case "paste-text":
            let joined = parts.dropFirst().joined(separator: " ")
            TestTextView.pastedText = (try? JSONDecoder().decode(String.self, from: Data(joined.utf8))) ?? ""
            reply("ok")
        default:
            reply("error unknown command")
        }
    }

    private func clearAll() {
        window.makeFirstResponder(nil)
        field.stringValue = ""
        textView.string = ""
        table.backspaces = 0
    }

    private func focus(_ name: String, initial: String) {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        clearAll()
        switch name {
        case "native-field":
            field.stringValue = initial
            window.makeFirstResponder(field)
            field.currentEditor()?.selectedRange = NSRange(location: (initial as NSString).length, length: 0)
            reply("ok")
        case "native-text":
            textView.string = initial
            window.makeFirstResponder(textView)
            textView.setSelectedRange(NSRange(location: (initial as NSString).length, length: 0))
            reply("ok")
        case "native-table":
            window.makeFirstResponder(table)
            table.selectRowIndexes([0], byExtendingSelection: false)
            reply("ok")
        default:
            window.makeFirstResponder(webView)
            let script = """
            (function () {
              for (const el of document.querySelectorAll('input, textarea')) el.value = '';
              document.getElementById('web-editable').textContent = '';
              const el = document.getElementById(\(json(name)));
              if (el.isContentEditable) { el.textContent = \(json(initial)); } else { el.value = \(json(initial)); }
              el.focus();
              const selection = window.getSelection();
              if (el.isContentEditable) {
                selection.selectAllChildren(el); selection.collapseToEnd();
              } else {
                el.setSelectionRange(el.value.length, el.value.length);
              }
              return true;
            })()
            """
            webView.evaluateJavaScript(script) { _, error in
                MainActor.assumeIsolated {
                    self.reply(error == nil ? "ok" : "error \(String(describing: error))")
                }
            }
        }
    }

    private func value(_ name: String) {
        switch name {
        case "native-field":
            reply(json(field.currentEditor()?.string ?? field.stringValue))
        case "native-text":
            reply(json(textView.string))
        default:
            let script = "(function(){ const el = document.getElementById(\(json(name))); return el.isContentEditable ? el.innerText : el.value; })()"
            webView.evaluateJavaScript(script) { result, _ in
                MainActor.assumeIsolated {
                    self.reply(self.json(result as? String ?? ""))
                }
            }
        }
    }
}

@main
enum TargetMain {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let target = Target()
        app.delegate = target
        app.setActivationPolicy(.regular)
        // ⌘V reaches text views through the Edit menu.
        let mainMenu = NSMenu()
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editItem.submenu = editMenu
        mainMenu.addItem(NSMenuItem())
        mainMenu.addItem(editItem)
        app.mainMenu = mainMenu
        withExtendedLifetime(target) { app.run() }
    }
}
