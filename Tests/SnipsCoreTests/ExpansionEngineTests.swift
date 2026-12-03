import XCTest
@testable import SnipsCore

/// A pretend text field: applies the engine's decisions the way the app does (including reading
/// the field's own line back for commands), so tests check the text the user would end up with.
private struct Field {
    var text = ""
    var snippets: [String: String]
    var engine: ExpansionEngine
    var errors: [String] = []
    var commands: [CommandParser.Result] = []
    var typedLines: [String?] = []
    var requests: [CommandRequest] = []
    /// Text after the caret (`text` is everything before it).
    var after = ""
    /// What followed the caret when the current command was started (the app reads this from
    /// the field through Accessibility).
    var followingText: CommandResolver.FollowingText?

    init(_ snippets: [String: String]) {
        self.snippets = snippets
        self.engine = ExpansionEngine(snippets: snippets)
    }

    mutating func type(_ string: String) {
        for character in string {
            key(.text(String(character)))
        }
    }

    /// ⌘V: the field gets the text, the engine only learns that something was pasted.
    mutating func paste(_ string: String) {
        XCTAssertEqual(engine.handle(.paste), .pass)
        text += string
    }

    /// Keystrokes the engine sees but the field handles differently (e.g. the accent menu).
    mutating func engineOnly(_ input: KeyInput) {
        XCTAssertEqual(engine.handle(input), .pass)
    }

    /// The field changes without the engine seeing keystrokes (autocorrect, smart dashes, …).
    mutating func fieldOnly(_ change: (inout String) -> Void) {
        change(&text)
    }

    /// The line before the caret (the caret is always at the end here).
    var currentLine: String {
        guard let newline = text.lastIndex(where: \.isNewline) else { return text }
        return String(text[text.index(after: newline)...])
    }

    mutating func key(_ input: KeyInput) {
        let wasTypingCommand = engine.isTypingCommand
        let decision = engine.handle(input)
        if !wasTypingCommand && engine.isTypingCommand { followingText = CommandResolver.FollowingText(after) }
        switch decision {
        case .pass:
            apply(input)
        case .expand(let expansion):
            delete(expansion.deleteCount)
            text += expansion.text
            if expansion.replayKey { apply(input) }
        case .command(let request):
            typedLines.append(request.typedLine)
            requests.append(request)
            // Like the app: decide from the field's own text and the typed line.
            let field = CommandResolver.FieldText(text: text, isComplete: true, textAfterCaret: after)
            switch CommandResolver.resolve(field: field, request: request, followingText: followingText, snippets: snippets) {
            case .passThrough:
                // Like the app: after the caret moved, a Return elsewhere keeps the command pending.
                engine.commandFinished(request.caretMoved ? .elsewhere : .notACommand)
                apply(input)
            case .reject(let message):
                errors.append(message)
                engine.commandFinished(.rejected)
            case .unknown:
                errors.append("unknown")
                engine.commandFinished(.rejected)
            case .run(let parsed, let verified):
                commands.append(parsed)
                switch parsed {
                case .add(let name, let value, let length):
                    snippets[name] = value
                    if verified { delete(length) }
                case .remove(let name, let length):
                    snippets[name] = nil
                    if verified { delete(length) }
                case .notACommand, .invalid:
                    XCTFail("run with \(parsed)")
                }
                engine.update(snippets: snippets)
                engine.commandFinished(.completed)
            }
        }
    }

    private mutating func apply(_ input: KeyInput) {
        switch input {
        case .text(let string): text += string
        case .backspace: if !text.isEmpty { text.removeLast() }
        case .tab: text += "\t"
        case .returnKey, .lineBreak: text += "\n"
        case .paste, .reset: break
        }
    }

    private mutating func delete(_ count: Int) {
        precondition(count <= text.count, "asked to delete \(count) chars from \(text.debugDescription)")
        text.removeLast(count)
    }
}

final class ExpansionEngineTests: XCTestCase {
    private let linkedin = "https://www.linkedin.com/in/jane-doe"
    private let phone = "+1 (555) 123-4567"

    private func field() -> Field {
        Field(["linkedin": linkedin, "phone": phone, "fn": "Jane Doe", "fname": "Jane"])
    }

    // MARK: Instant expansion

    func testExpandsAsSoonAsTriggerIsTyped() {
        var f = field()
        f.type("/linkedin")
        XCTAssertEqual(f.text, linkedin)
    }

    func testTriggersAreCaseInsensitive() {
        var f = field()
        f.type("/LinkedIn")
        XCTAssertEqual(f.text, linkedin)
    }

    func testExpandsMidSentence() {
        var f = field()
        f.type("Call me at /phone today")
        XCTAssertEqual(f.text, "Call me at \(phone) today")
    }

    func testExpandsAfterOpeningPunctuation() {
        var f = field()
        f.type("(\"/phone")
        XCTAssertEqual(f.text, "(\"\(phone)")
    }

    func testIgnoresTriggersInsideWordsUrlsAndPaths() {
        for input in ["and/phone", "https://example.com/phone", "~/phone", "a//phone", "x:/phone"] {
            var f = field()
            f.type(input)
            XCTAssertEqual(f.text, input, input)
        }
    }

    func testUnknownTriggerIsLeftAlone() {
        var f = field()
        f.type("/nope ")
        XCTAssertEqual(f.text, "/nope ")
    }

    func testInstantExpansionFiresBeforeLongerUnknownWords() {
        // Documented trade-off: a trigger expands the moment it's complete.
        var f = Field(["ph": "555"])
        f.type("/phd ")
        XCTAssertEqual(f.text, "555d ")

        // When both exist, the shorter one waits so the longer one can be typed.
        f = Field(["ph": "555", "phd": "Doctor"])
        f.type("/phd")
        XCTAssertEqual(f.text, "Doctor")
    }

    func testTwoExpansionsInARow() {
        var f = field()
        f.type("/linkedin /phone")
        XCTAssertEqual(f.text, "\(linkedin) \(phone)")
    }

    // MARK: Triggers that are a prefix of another trigger

    func testPrefixTriggerWaitsForSpace() {
        var f = field()
        f.type("/fn")
        XCTAssertEqual(f.text, "/fn", "must not expand while /fname is still possible")
        f.type(" ")
        XCTAssertEqual(f.text, "Jane Doe ")
    }

    func testLongerTriggerExpandsInstantly() {
        var f = field()
        f.type("/fname")
        XCTAssertEqual(f.text, "Jane")
    }

    func testPrefixTriggerExpandsOnPunctuationTabAndReturn() {
        var f = field()
        f.type("/fn,")
        XCTAssertEqual(f.text, "Jane Doe,")

        f = field()
        f.type("/fn")
        f.key(.tab)
        XCTAssertEqual(f.text, "Jane Doe\t")

        f = field()
        f.type("/fn")
        f.key(.returnKey)
        XCTAssertEqual(f.text, "Jane Doe\n")
    }

    func testPrefixOfCommandWordWaits() {
        var f = Field(["a": "apple"])
        f.type("/a")
        XCTAssertEqual(f.text, "/a")
        f.type(" ")
        XCTAssertEqual(f.text, "apple ")
    }

    func testWrappedInParentheses() {
        var f = field()
        f.type("(/fn)")
        XCTAssertEqual(f.text, "(Jane Doe)")
    }

    // MARK: Editing and caret movement

    func testBackspaceIsTracked() {
        var f = field()
        f.type("/linkex")
        f.key(.backspace)
        f.type("din")
        XCTAssertEqual(f.text, linkedin)
    }

    func testResetForgetsPartialTrigger() {
        var f = field()
        f.type("/link")
        f.key(.reset) // e.g. the user clicked elsewhere
        f.type("edin")
        XCTAssertEqual(f.text, "/linkedin")
    }

    func testAfterResetUnknownTextCountsAsBoundary() {
        var f = field()
        f.type("hello")
        f.key(.reset)
        f.type("/phone")
        XCTAssertEqual(f.text, "hello" + phone)
    }

    func testComposedCharactersCountAsOne() {
        var f = field()
        f.key(.text("é"))
        f.type(" /phone")
        XCTAssertEqual(f.text, "é \(phone)")
    }

    func testVeryLongLineStillExpands() {
        var f = field()
        f.type(String(repeating: "word ", count: 600))
        f.type("/phone")
        XCTAssertTrue(f.text.hasSuffix(" " + phone))
    }

    func testPastedTriggerNeverExpands() {
        var f = field()
        f.paste("/linkedin")
        f.type(" ")
        XCTAssertEqual(f.text, "/linkedin ")
    }

    // MARK: /add

    func testAddCommandSavesAndClearsTheLine() {
        var f = field()
        f.type("/add email jane@example.com")
        f.key(.returnKey)
        XCTAssertEqual(f.commands, [.add(name: "email", text: "jane@example.com", length: 27)])
        XCTAssertEqual(f.text, "")
        XCTAssertEqual(f.errors, [])

        f.type("/email")
        XCTAssertEqual(f.text, "jane@example.com")
    }

    func testAddKeepsSpacesInsideTextAndTrimsEnds() {
        var f = field()
        f.type("/add addr   12 Main St, Apt 4  ")
        f.key(.returnKey)
        XCTAssertEqual(f.commands, [.add(name: "addr", text: "12 Main St, Apt 4", length: 31)])
    }

    func testAddAcceptsSlashAndCapitalsInName() {
        var f = field()
        f.type("/ADD /GitHub https://github.com/jane")
        f.key(.returnKey)
        XCTAssertEqual(f.commands, [.add(name: "github", text: "https://github.com/jane", length: 36)])
    }

    func testAddUpdatesExistingSnippet() {
        var f = field()
        f.type("/add phone 555-0000")
        f.key(.returnKey)
        f.type("/phone")
        XCTAssertEqual(f.text, "555-0000")
    }

    func testAddWithPastedText() {
        var f = field()
        f.type("/add li ")
        f.paste("https://www.linkedin.com/in/pasted")
        f.key(.returnKey)
        XCTAssertEqual(f.typedLines, [nil], "pasted text is unknown to the engine")
        XCTAssertEqual(f.commands, [.add(name: "li", text: "https://www.linkedin.com/in/pasted", length: 42)])
        XCTAssertEqual(f.text, "")
    }

    func testAddWithLeadingIndentationKeepsIndentation() {
        var f = field()
        f.type("  /add x yes")
        f.key(.returnKey)
        XCTAssertEqual(f.commands, [.add(name: "x", text: "yes", length: 10)])
        XCTAssertEqual(f.text, "  ")
    }

    func testAddOnNewLineAfterOtherText() {
        var f = field()
        f.type("Dear team,")
        f.key(.returnKey)
        f.type("/add x yes")
        f.key(.returnKey)
        XCTAssertEqual(f.commands, [.add(name: "x", text: "yes", length: 10)])
        XCTAssertEqual(f.text, "Dear team,\n")
    }

    func testCommandMustStartTheLine() {
        var f = field()
        f.type("you can /add x some text")
        f.key(.returnKey)
        XCTAssertEqual(f.commands, [])
        XCTAssertEqual(f.text, "you can /add x some text\n")
    }

    func testNoCommandRightAfterAnExpansion() {
        var f = field()
        f.type("/phone")
        f.type("/add x y")
        f.key(.returnKey)
        XCTAssertEqual(f.commands, [])
    }

    func testTriggersDoNotExpandInsideCommandText() {
        var f = field()
        f.type("/add sig Find me at /linkedin")
        f.key(.returnKey)
        XCTAssertEqual(f.commands, [.add(name: "sig", text: "Find me at /linkedin", length: 29)])
    }

    func testAddWithoutTextIsRejectedAndSecondReturnPassesThrough() {
        var f = field()
        f.type("/add fn")
        f.key(.returnKey)
        XCTAssertEqual(f.errors.count, 1)
        XCTAssertEqual(f.text, "/add fn", "Return is held back and the text kept")
        f.key(.returnKey)
        XCTAssertEqual(f.text, "/add fn\n")
        XCTAssertEqual(f.commands, [])
    }

    func testBareAddIsRejected() {
        var f = field()
        f.type("/add")
        f.key(.returnKey)
        XCTAssertEqual(f.errors.count, 1)
    }

    func testAddRejectsBadNames() {
        for name in ["my.name", "add", "remove", String(repeating: "x", count: 33), "naïve"] {
            var f = field()
            f.type("/add \(name) value")
            f.key(.returnKey)
            XCTAssertEqual(f.commands, [], name)
            XCTAssertEqual(f.errors.count, 1, name)
        }
    }

    func testFixingARejectedCommandThenReturnRunsIt() {
        var f = field()
        f.type("/add fn")
        f.key(.returnKey)
        f.type(" Janet")
        f.key(.returnKey)
        XCTAssertEqual(f.commands, [.add(name: "fn", text: "Janet", length: 13)])
        XCTAssertEqual(f.text, "")
    }

    func testAddrSnippetIsNotTheAddCommand() {
        var f = Field(["addr": "12 Main St"])
        f.type("/addr")
        XCTAssertEqual(f.text, "12 Main St")
    }

    // MARK: /remove

    func testRemoveCommand() {
        var f = field()
        f.type("/remove phone")
        f.key(.returnKey)
        XCTAssertEqual(f.commands, [.remove(name: "phone", length: 13)])
        XCTAssertEqual(f.text, "")
        f.type("/phone ")
        XCTAssertEqual(f.text, "/phone ")
    }

    func testRemoveUnknownSnippetIsRejected() {
        var f = field()
        f.type("/remove nope")
        f.key(.returnKey)
        XCTAssertEqual(f.errors.count, 1)
        XCTAssertEqual(f.commands, [])
    }

    func testRemoveThatIsNotOursPassesThrough() {
        var f = field()
        f.type("/remove @bob from channel")
        f.key(.returnKey)
        XCTAssertEqual(f.errors, [])
        XCTAssertEqual(f.text, "/remove @bob from channel\n")
    }

    // MARK: Commands are checked against the field (review findings)

    func testHeldKeyAccentUsesWhatTheFieldShows() {
        // Hold "a", pick "á" from the accent menu: the engine sees "aaa2", the field shows "á".
        var f = field()
        f.type("Meeting notes for Friday")
        f.key(.returnKey)
        f.type("/add city Bogot")
        f.engineOnly(.text("a"))
        f.engine.markLineUncertain()
        f.engineOnly(.text("a"))
        f.engineOnly(.text("2"))
        f.fieldOnly { $0 += "á" }
        f.key(.returnKey)
        XCTAssertEqual(f.typedLines, [nil])
        XCTAssertEqual(f.commands, [.add(name: "city", text: "Bogotá", length: 16)])
        XCTAssertEqual(f.text, "Meeting notes for Friday\n", "nothing before the command is deleted")
    }

    func testSmartDashesInFieldDoNotCauseOverDeletion() {
        var f = field()
        f.type("Hello")
        f.key(.returnKey)
        f.type("/add note a--b")
        f.fieldOnly { $0 = $0.replacingOccurrences(of: "--", with: "—") }
        f.key(.returnKey)
        XCTAssertEqual(f.commands, [.add(name: "note", text: "a—b", length: 13)])
        XCTAssertEqual(f.text, "Hello\n")
    }

    func testCommandTypedAfterExistingTextIsNotACommand() {
        // The user clicked at the end of "Hello" (so Snips can't know what's before the caret)
        // and typed a command. The field shows "Hello/add ...", which isn't a command.
        var f = field()
        f.fieldOnly { $0 = "Hello" }
        f.type("/add zz yes")
        f.key(.returnKey)
        XCTAssertEqual(f.commands, [])
        XCTAssertEqual(f.text, "Hello/add zz yes\n")
    }

    func testTypedLineIsReportedWhenCertain() {
        var f = field()
        f.type("/add x yes")
        f.key(.returnKey)
        XCTAssertEqual(f.typedLines, ["/add x yes"])
    }

    func testPasteOutsideCommandForgetsTheLine() {
        var engine = ExpansionEngine(snippets: ["fn": "Jane"])
        for character in "and" { _ = engine.handle(.text(String(character))) }
        _ = engine.handle(.paste)
        // After a paste the text before the caret is unknown, which counts as a word boundary.
        var last = Decision.pass
        for character in "/fn" { last = engine.handle(.text(String(character))) }
        if case .expand = last {} else { XCTFail("expected an expansion, got \(last)") }
    }

    func testVeryLongAddIsStillACommand() {
        var f = field()
        let long = String(repeating: "x", count: ExpansionEngine.maxBufferLength + 50)
        f.type("/add big ")
        f.paste(long)
        f.key(.returnKey)
        XCTAssertEqual(f.typedLines, [nil])
        XCTAssertEqual(f.errors.count, 1, "too long for a snippet, so it's refused rather than sent")
        XCTAssertTrue(f.text.hasPrefix("/add big "), "the text is left alone")
    }

    func testTypedOverflowKeepsCommandAndSuppressesExpansion() {
        var engine = ExpansionEngine(snippets: ["fn": "Jane"])
        for character in "/add big " { _ = engine.handle(.text(String(character))) }
        for _ in 0..<(ExpansionEngine.maxBufferLength + 10) { _ = engine.handle(.text("x")) }
        var last = Decision.pass
        for character in " /fn " { last = engine.handle(.text(String(character))) }
        XCTAssertEqual(last, .pass, "no expansion inside a command")
        XCTAssertEqual(engine.handle(.returnKey), .command(CommandRequest(typedLine: nil, head: "/add big")))
    }

    func testTenThousandCharacterSnippetCanBeTyped() {
        var f = field()
        let text = String(repeating: "y", count: SnippetText.maxLength)
        f.type("/add big \(text)")
        f.key(.returnKey)
        XCTAssertEqual(f.typedLines, ["/add big \(text)"])
        XCTAssertEqual(f.snippets["big"], text)
        XCTAssertEqual(f.text, "")
    }

    func testIsTypingCommand() {
        var engine = ExpansionEngine(snippets: [:])
        for character in "/add" { _ = engine.handle(.text(String(character))) }
        XCTAssertFalse(engine.isTypingCommand, "could still become /addr")
        _ = engine.handle(.text(" "))
        XCTAssertTrue(engine.isTypingCommand)
        _ = engine.handle(.reset)
        XCTAssertFalse(engine.isTypingCommand)
    }

    func testRetryLaterLetsTheNextReturnTryAgain() {
        var engine = ExpansionEngine(snippets: [:])
        for character in "/add x " { _ = engine.handle(.text(String(character))) }
        _ = engine.handle(.paste)
        let request = CommandRequest(typedLine: nil, head: "/add x")
        XCTAssertEqual(engine.handle(.returnKey), .command(request))
        engine.commandFinished(.retryLater)
        XCTAssertEqual(engine.handle(.returnKey), .command(request), "not treated as a refused command")
        engine.commandFinished(.rejected)
        XCTAssertEqual(engine.handle(.returnKey), .pass, "after a refusal, Return goes through")
    }

    func testBackspacingIntoAnExpansionKeepsWordBoundaries() {
        var f = field()
        f.type("/fname")          // "Jane"
        f.key(.backspace)         // "Jan"
        f.type("/ph")
        XCTAssertEqual(f.text, "Jan/ph", "a trigger right after a letter doesn't count")
    }

    func testSnippetThatLooksLikeACommandIsNotRun() {
        var f = Field(["help": "/add name text"])
        f.type("/help")
        f.key(.returnKey)
        XCTAssertEqual(f.typedLines, [], "an expanded line is never a command")
        XCTAssertEqual(f.text, "/add name text\n")
    }

    // MARK: The caret moves while a command is typed (review round 3)

    func testArrowKeysToFixATypoStillRunTheCommand() {
        var f = field()
        f.type("/add phone 555-1243")
        f.key(.reset)                       // ←←
        f.fieldOnly { $0 = "/add phone 555-12" }
        f.after = "43"
        f.type("34")                        // retype the digits
        f.fieldOnly { $0 = "/add phone 555-1234" }
        f.after = "43"
        f.key(.returnKey)
        XCTAssertEqual(f.errors, [CommandResolver.notAtEndMessage], "cursor isn't at the end yet")
        XCTAssertEqual(f.text, "/add phone 555-1234")

        f.key(.reset)                       // → → to the end
        f.fieldOnly { $0 = "/add phone 555-1234" }
        f.after = ""
        f.key(.returnKey)
        XCTAssertEqual(f.requests.last?.caretMoved, true)
        XCTAssertEqual(f.requests.last?.head, "/add phone")
        XCTAssertEqual(f.snippets["phone"], "555-1234")
        XCTAssertEqual(f.text, "")
    }

    func testSwitchingAppsToCopyThenPastingStillRunsTheCommand() {
        var f = field()
        f.type("/add cover ")
        f.key(.reset)                       // ⌘Tab away and back
        f.paste("Dear Hiring Manager,\n\nThanks,\nJane")
        f.key(.returnKey)
        XCTAssertEqual(f.snippets["cover"], "Dear Hiring Manager,\n\nThanks,\nJane")
        XCTAssertEqual(f.text, "")
    }

    func testPasteThenOptionDeleteStillRunsTheCommand() {
        var f = field()
        f.type("/add cover ")
        f.paste("Dear team, thanks for")
        f.key(.reset)                       // ⌥⌫
        f.fieldOnly { $0 = "/add cover Dear team, thanks " }
        f.key(.returnKey)
        XCTAssertEqual(f.snippets["cover"], "Dear team, thanks")
        XCTAssertEqual(f.text, "")
    }

    func testAbandonedCommandDoesNotSwallowReturnElsewhere() {
        var f = field()
        f.type("/add co")
        f.key(.reset)                       // clicked into another field
        f.fieldOnly { $0 = "" }
        f.type("hello")
        f.key(.returnKey)
        XCTAssertEqual(f.errors, [])
        XCTAssertEqual(f.text, "hello\n")
    }

    func testReturnElsewhereKeepsTheCommandPending() {
        // Review round 4: /add cover in a chat box, then a Return somewhere else (a URL bar, a
        // quick switcher), then back to paste the letter and press Return.
        var f = field()
        f.type("/add cover ")
        let chatBox = f.text
        f.key(.reset)                                   // switch away
        f.fieldOnly { $0 = "" }
        f.type("docs.example.com")
        f.key(.returnKey)                               // Return somewhere else
        XCTAssertEqual(f.errors, [])
        XCTAssertEqual(f.text, "docs.example.com\n", "that Return went through")

        f.fieldOnly { $0 = chatBox }                    // back in the chat box
        f.key(.reset)
        f.paste("Dear Hiring Manager,\nJane")
        f.key(.returnKey)
        XCTAssertEqual(f.snippets["cover"], "Dear Hiring Manager,\nJane")
        XCTAssertEqual(f.text, "", "the command was run, not sent")
    }

    func testClickingBelowAnUnfinishedCommandThenReturnIsRefused() {
        var f = field()
        f.fieldOnly { $0 = "Line A\n" }
        f.after = "\nLine B paragraph"
        f.type("/add cover ")
        f.key(.reset)                                   // click at the end of the next line
        f.fieldOnly { $0 += "\nLine B paragraph" }
        f.after = ""
        f.key(.returnKey)
        XCTAssertEqual(f.errors, [CommandResolver.notOnCommandLineMessage])
        XCTAssertEqual(f.text, "Line A\n/add cover \nLine B paragraph", "nothing deleted")
        XCTAssertNil(f.snippets["cover"])
        f.key(.returnKey)                               // Return again: an ordinary line break
        XCTAssertEqual(f.text, "Line A\n/add cover \nLine B paragraph\n")
    }

    // Review round 5: a paste anywhere must not make lines below the command count as its text.

    func testPasteElsewhereThenClickBelowIsRefused() {
        var f = field()
        f.fieldOnly { $0 = "Line A\n" }
        f.after = "\nLine B paragraph"
        f.type("/add cover ")
        let notes = (f.text, f.after)
        f.key(.reset)                                   // ⌘Tab to the browser
        f.fieldOnly { $0 = "" }; f.after = ""
        f.paste("https://example.com")                  // paste a URL there
        f.key(.returnKey)                               // Return there goes through
        f.fieldOnly { $0 = notes.0 + notes.1 }          // back in Notes, click at the end
        f.after = ""
        f.key(.reset)
        f.key(.returnKey)
        XCTAssertEqual(f.errors.last, CommandResolver.notOnCommandLineMessage)
        XCTAssertNil(f.snippets["cover"])
        XCTAssertEqual(f.text, "Line A\n/add cover \nLine B paragraph")
    }

    func testBareAddAboveANoteNeverOverwritesASnippet() {
        var f = field()
        f.after = "\nPhone the recruiter back on Friday"
        f.type("/add ")
        f.key(.reset)                                   // click at the end of the note below
        f.fieldOnly { $0 += "\nPhone the recruiter back on Friday" }
        f.after = ""
        f.paste("https://jobs.example.com/123")
        f.key(.returnKey)
        XCTAssertEqual(f.snippets["phone"], "+1 (555) 123-4567", "the saved phone number is untouched")
        XCTAssertEqual(f.errors.last, CommandResolver.notOnCommandLineMessage)
    }

    func testClickingBackAtTheEndOfTheNoteThenPastingIsRefused() {
        var f = field()
        f.fieldOnly { $0 = "Applications\n" }
        f.after = "\nAcme: applied Mon\nGlobex: call Friday"
        f.type("/add cover ")
        f.key(.reset)                                   // ⌘Tab away to copy, click back at the end
        f.fieldOnly { $0 += "\nAcme: applied Mon\nGlobex: call Friday" }
        f.after = ""
        f.paste("\nDear Hiring Manager,\nJane")
        f.key(.returnKey)
        XCTAssertNil(f.snippets["cover"])
        XCTAssertTrue(f.text.contains("Acme: applied Mon\nGlobex: call Friday"), "the notes are untouched")
    }

    func testCommandMidNoteWithCaretRestoredStillWorks() {
        var f = field()
        f.fieldOnly { $0 = "Applications\n" }
        f.after = "\nAcme: applied Mon"
        f.type("/add cover ")
        f.key(.reset)                                   // ⌘Tab away and back: caret restored
        f.paste("Dear Hiring Manager,\nJane")
        f.key(.returnKey)
        XCTAssertEqual(f.snippets["cover"], "Dear Hiring Manager,\nJane")
        XCTAssertEqual(f.text, "Applications\n")
        XCTAssertEqual(f.after, "\nAcme: applied Mon")
    }

    func testClickInsidePastedLetterThenReturnIsRefused() {
        var f = field()
        f.fieldOnly { $0 = "Applications\n" }
        f.after = "\nAcme: applied Mon"
        f.type("/add cover ")
        f.paste("Dear Hiring Manager,\nI'd love to hear from yo\nSincerely,\nJane Doe")
        f.key(.reset)                                   // click at the end of "hear from yo"
        f.fieldOnly { $0 = "Applications\n/add cover Dear Hiring Manager,\nI'd love to hear from yo" }
        f.after = "\nSincerely,\nJane Doe\nAcme: applied Mon"
        f.type("u.")
        f.fieldOnly { $0 += "u." }
        f.key(.returnKey)
        XCTAssertNil(f.snippets["cover"], "a cut-short letter must not be saved")
        XCTAssertEqual(f.errors.last, CommandResolver.notAtEndMessage)
    }

    func testPendingCommandExpires() {
        var engine = ExpansionEngine(snippets: [:])
        var clock = Date(timeIntervalSince1970: 1_000_000)
        engine.now = { clock }
        for character in "/add x y" { _ = engine.handle(.text(String(character))) }
        _ = engine.handle(.reset)
        clock += ExpansionEngine.pendingCommandLifetime + 1
        XCTAssertEqual(engine.handle(.returnKey), .pass)
    }

    func testSoftLineBreakInsideACommandMakesItMultiLine() {
        var f = field()
        f.type("/add sig Best,")
        f.key(.lineBreak)                   // Shift-Return in a chat app
        f.type("Jane")
        f.key(.returnKey)
        XCTAssertEqual(f.snippets["sig"], "Best,\nJane")
        XCTAssertEqual(f.text, "")
    }

    func testSoftLineBreakOutsideACommandEndsTheLine() {
        var f = field()
        f.type("/fn")
        f.key(.lineBreak)
        XCTAssertEqual(f.text, "Jane Doe\n")
    }

    // MARK: Snippet set changes

    func testUpdatingSnippetsChangesWhichTriggersWait() {
        var engine = ExpansionEngine(snippets: ["fn": "A"])
        for character in "/fn" { _ = engine.handle(.text(String(character))) }
        engine.reset()

        engine.update(snippets: ["fn": "A", "fname": "B"])
        var decisions: [Decision] = []
        for character in "/fn" { decisions.append(engine.handle(.text(String(character)))) }
        XCTAssertEqual(decisions.last, .pass)
    }
}
