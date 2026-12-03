import AppKit
import SnipsCore

/// A minimal add/edit dialog for people who prefer clicking to typing `/add`.
@MainActor
enum SnippetEditor {
    struct Result {
        var name: String
        var text: String
    }

    /// Shows the dialog until the user enters something valid or cancels.
    /// `validate` returns an error message to show, or nil to accept.
    static func run(
        title: String,
        name: String = "",
        text: String = "",
        validate: (Result) -> String?
    ) -> Result? {
        NSApp.activate(ignoringOtherApps: true)

        let nameField = NSTextField(string: name)
        nameField.placeholderString = "linkedin"

        // Multi-line, so snippets like an address or a cover letter can be written here too.
        let textScroll = NSTextView.scrollableTextView()
        let textView = textScroll.documentView as! NSTextView
        textView.string = text
        textView.isRichText = false
        textView.allowsUndo = true
        textView.font = .systemFont(ofSize: NSFont.systemFontSize)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textScroll.borderType = .bezelBorder
        textScroll.hasVerticalScroller = true
        textScroll.translatesAutoresizingMaskIntoConstraints = false
        let message = NSTextField(wrappingLabelWithString: "")
        message.textColor = .systemRed
        message.isHidden = true

        let grid = NSGridView(views: [
            [NSTextField(labelWithString: "Name:"), nameField],
            [NSTextField(labelWithString: "Text:"), textScroll],
        ])
        grid.column(at: 0).xPlacement = .trailing
        grid.row(at: 1).yPlacement = .top
        grid.rowSpacing = 8
        grid.columnSpacing = 8
        nameField.widthAnchor.constraint(equalToConstant: 320).isActive = true
        textScroll.widthAnchor.constraint(equalToConstant: 320).isActive = true
        textScroll.heightAnchor.constraint(equalToConstant: 96).isActive = true

        let stack = NSStackView(views: [grid, message])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.frame = NSRect(x: 0, y: 0, width: 380, height: 150)

        while true {
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = "Type /name anywhere to insert the text."
            alert.addButton(withTitle: "Save")
            alert.addButton(withTitle: "Cancel")
            stack.layoutSubtreeIfNeeded()
            stack.setFrameSize(stack.fittingSize)
            alert.accessoryView = stack
            alert.window.initialFirstResponder = name.isEmpty ? nameField : textView

            guard alert.runModal() == .alertFirstButtonReturn else { return nil }

            let result = Result(name: nameField.stringValue, text: textView.string)
            if let error = validate(result) {
                message.stringValue = error
                message.isHidden = false
                continue
            }
            return result
        }
    }

    static func confirmRemoval(of name: String) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Delete /\(name)?"
        alert.informativeText = "This can't be undone."
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        return alert.runModal() == .alertFirstButtonReturn
    }

    static func showError(_ title: String, _ message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }
}
