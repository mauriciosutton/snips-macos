import XCTest
@testable import SnipsCore

final class CommandResolverTests: XCTestCase {
    private let snippets = ["fn": "Jane", "phone": "555"]

    /// `typed` known: Snips followed the typing. `typed` nil: it didn't, and `head` is what it saw.
    private func resolve(
        _ fieldText: String?,
        complete: Bool = true,
        rest: String = "",
        typed: String?,
        head: String = "/add",
        caretMoved: Bool = false,
        following: String? = nil
    ) -> CommandResolver.Resolution {
        CommandResolver.resolve(
            field: fieldText.map { CommandResolver.FieldText(text: $0, isComplete: complete, textAfterCaret: rest) },
            request: CommandRequest(typedLine: typed, head: head, caretMoved: caretMoved),
            followingText: following.map(CommandResolver.FollowingText.init),
            snippets: snippets
        )
    }

    // MARK: Field confirms the typing

    func testConfirmedAddRunsAndMayDelete() {
        XCTAssertEqual(resolve("Notes\n/add x yes", typed: "/add x yes"),
                       .run(.add(name: "x", text: "yes", length: 10), verified: true))
    }

    func testIndentedCommandIsConfirmed() {
        XCTAssertEqual(resolve("  /add x yes", typed: "  /add x yes"),
                       .run(.add(name: "x", text: "yes", length: 10), verified: true))
    }

    func testTextBeforeTheCommandMakesItNotACommand() {
        // The user clicked after "Hello" and typed; Snips couldn't see "Hello".
        XCTAssertEqual(resolve("Hello/add zz yes", typed: "/add zz yes"), .passThrough)
    }

    func testSomeoneElsesSlashCommandPassesThrough() {
        XCTAssertEqual(resolve("/remove @bob", typed: "/remove @bob"), .passThrough)
    }

    func testInvalidCommandIsRejected() {
        guard case .reject = resolve("/add fn", typed: "/add fn") else { return XCTFail() }
    }

    func testTextAfterTheCaretIsRejected() {
        XCTAssertEqual(resolve("/add x yes", rest: " and more", typed: "/add x yes"),
                       .reject(CommandResolver.notAtEndMessage))
        XCTAssertEqual(resolve("/add x yes", rest: "   ", typed: "/add x yes"),
                       .run(.add(name: "x", text: "yes", length: 10), verified: true))
    }

    // MARK: Field differs from the typing

    func testLengthLimitedFieldIsRejectedNotSaved() {
        // maxlength=20 cut "/add phone +1 (555) 123-4567" short.
        XCTAssertEqual(resolve("/add phone +1 (555)", typed: "/add phone +1 (555) 123-4567"),
                       .reject(CommandResolver.truncatedMessage))
    }

    func testFieldThatHasNotCaughtUpIsRejectedNotPassedThrough() {
        XCTAssertEqual(resolve("/ad", typed: "/add x yes"), .reject(CommandResolver.truncatedMessage))
        XCTAssertEqual(resolve("", typed: "/add x yes"), .reject(CommandResolver.truncatedMessage))
    }

    func testAutocorrectedFieldIsTrusted() {
        XCTAssertEqual(resolve("/add note a—b", typed: "/add note a--b"),
                       .run(.add(name: "note", text: "a—b", length: 13), verified: true))
    }

    func testChangedFieldThatIsNoLongerACommandIsRejected() {
        XCTAssertEqual(resolve("Hello/add x a—b", typed: "/add x a--b"), .reject(CommandResolver.notFoundMessage))
    }

    // MARK: Unknown typing on the command's own line (paste, held keys)

    func testPastedMultiLineTextIsFoundAndSaved() {
        let letter = "Dear Hiring Manager,\n\nI'm excited to apply.\n\nSincerely,\nJane"
        let field = "Some earlier note\n/add cover \(letter)"
        XCTAssertEqual(resolve(field, typed: nil, head: "/add cover"),
                       .run(.add(name: "cover", text: letter, length: 11 + letter.count), verified: true))
    }

    func testHeldKeyAccentUsesTheField() {
        XCTAssertEqual(resolve("/add city Bogotá", typed: nil, head: "/add city"),
                       .run(.add(name: "city", text: "Bogotá", length: 16), verified: true))
    }

    func testNoCommandInFieldIsRejectedNotSent() {
        XCTAssertEqual(resolve("just some text", typed: nil, head: "/add cover"), .reject(CommandResolver.notFoundMessage))
    }

    func testCommandStartOutsideTheReadWindowIsRejected() {
        XCTAssertEqual(resolve("/add x yes", complete: false, typed: nil, head: "/add x"), .reject(CommandResolver.notFoundMessage))
        XCTAssertEqual(resolve("tail\n/add x yes", complete: false, typed: nil, head: "/add x"),
                       .run(.add(name: "x", text: "yes", length: 10), verified: true))
    }

    func testOlderCommandLineAboveIsNeverUsed() {
        // Review round 3: the new command was typed after "Cover letter" (so it isn't at a line
        // start); the nearest line starting with /add is an old /linkedin one.
        let field = "My job hunt notes\n/add linkedin https://www.linkedin.com/in/jane-doe\n"
            + "Applied to Acme on Monday, call Friday\nCover letter/add cover Dear Hiring Manager,\n\nI'm excited to apply.\nJane"
        XCTAssertEqual(resolve(field, typed: nil, head: "/add cover"), .reject(CommandResolver.notFoundMessage))

        let accent = "/add fn Jane Doe\nNotes: /add city Bogotá"
        XCTAssertEqual(resolve(accent, typed: nil, head: "/add city"), .reject(CommandResolver.notFoundMessage))
    }

    func testSameCommandStartTwiceIsAmbiguous() {
        let field = "/add cover old draft\nsee /add cover new draft"
        XCTAssertEqual(resolve(field, typed: nil, head: "/add cover"), .reject(CommandResolver.notFoundMessage))
    }

    func testHeadMatchesCaseInsensitivelyButNotAsAPrefixOfALongerName() {
        XCTAssertEqual(resolve("/Add Cover hi", typed: nil, head: "/add cover"),
                       .run(.add(name: "cover", text: "hi", length: 13), verified: true))
        XCTAssertEqual(resolve("/add covers hi", typed: nil, head: "/add cover"), .reject(CommandResolver.notFoundMessage))
    }

    // MARK: The caret moved after the command was typed

    func testFixedTypoThenReturnRuns() {
        // Typed "/add phone 555-1243", used the arrow keys to fix it, then went back to the end.
        XCTAssertEqual(resolve("/add phone 555-1234", typed: nil, head: "/add phone", caretMoved: true),
                       .run(.add(name: "phone", text: "555-1234", length: 19), verified: true))
    }

    func testFixedTypoWithCaretMidLineIsRejected() {
        XCTAssertEqual(resolve("/add phone 555-12", rest: "34", typed: nil, head: "/add phone", caretMoved: true),
                       .reject(CommandResolver.notAtEndMessage))
    }

    func testSwitchedAppsToCopyThenPastedLetterRuns() {
        let letter = "Dear Hiring Manager,\n\nThanks,\nJane"
        XCTAssertEqual(resolve("/add cover \(letter)", typed: nil, head: "/add cover", caretMoved: true, following: ""),
                       .run(.add(name: "cover", text: letter, length: 11 + letter.count), verified: true))
    }

    func testMultiLineAfterCaretMoveNeedsTheFollowingTextIntact() {
        let letter = "Dear Hiring Manager,\nJane"
        // Command mid-note: "\nAcme" followed it. The caret is still right before "\nAcme".
        XCTAssertEqual(resolve("/add cover \(letter)", rest: "\nAcme", typed: nil, head: "/add cover", caretMoved: true, following: "\nAcme"),
                       .run(.add(name: "cover", text: letter, length: 11 + letter.count), verified: true))
        // The caret was moved past "\nAcme": those lines aren't the command's.
        XCTAssertEqual(resolve("/add cover \nAcme\(letter)", typed: nil, head: "/add cover", caretMoved: true, following: "\nAcme"),
                       .reject(CommandResolver.notOnCommandLineMessage))
        // Nothing known about what followed: refuse a multi-line command after a caret move.
        XCTAssertEqual(resolve("/add cover \(letter)", typed: nil, head: "/add cover", caretMoved: true),
                       .reject(CommandResolver.notOnCommandLineMessage))
    }

    func testCaretInsideTheCommandsOwnTextIsRefused() {
        // Review round 6: a pasted letter, then a click at the end of one of its lines.
        let field = "Applications\n/add cover Dear Hiring Manager,\n\nI'd love to"
        let after = " hear from you.\nSincerely,\nJane Doe\nAcme: applied Mon"
        XCTAssertEqual(resolve(field, rest: after, typed: nil, head: "/add cover", caretMoved: true, following: "\nAcme: applied Mon"),
                       .reject(CommandResolver.notAtEndMessage))
        // At the end of the letter's first line: also inside the command.
        XCTAssertEqual(resolve("/add cover Dear Hiring Manager,", rest: "\nJane\nAcme", typed: nil, head: "/add cover", caretMoved: true, following: "\nAcme"),
                       .reject(CommandResolver.notAtEndMessage))
        // Unknown following text: anything after the caret makes it uncertain.
        XCTAssertEqual(resolve("/add cover Dear Hiring Manager,", rest: "\nJane", typed: nil, head: "/add cover", caretMoved: true),
                       .reject(CommandResolver.notAtEndMessage))
    }

    func testReturnSomewhereElseAfterAbandoningACommandPassesThrough() {
        XCTAssertEqual(resolve("A different message", typed: nil, head: "/add co", caretMoved: true),
                       .passThrough)
    }

    func testLinesBelowAnUnfinishedCommandAreNotItsText() {
        // Review round 4: "/add cover " left on a line, then a click at the end of the paragraph
        // below and Return (to start a new line). Nothing was pasted.
        XCTAssertEqual(resolve("Line A\n/add cover \nLine B paragraph", typed: nil, head: "/add cover", caretMoved: true),
                       .reject(CommandResolver.notOnCommandLineMessage))
        XCTAssertEqual(resolve("/add \nPhone the recruiter back on Friday", typed: nil, head: "/add", caretMoved: true),
                       .reject(CommandResolver.notOnCommandLineMessage))
        XCTAssertEqual(resolve("/add co\nhello", typed: nil, head: "/add", caretMoved: true),
                       .reject(CommandResolver.notOnCommandLineMessage))
    }

    func testFixingATypoInsidePastedTextStillWorks() {
        let letter = "Dear Hiring Manager,\nThanks,\nJane"
        XCTAssertEqual(resolve("/add cover \(letter)", typed: nil, head: "/add cover", caretMoved: true, following: ""),
                       .run(.add(name: "cover", text: letter, length: 11 + letter.count), verified: true))
    }

    func testSomeoneElsesSlashCommandWithUnknownTypingPassesThrough() {
        // Slack: "/remove @Bob Smith" with the mention picked from a popup (not typed).
        XCTAssertEqual(resolve("/remove @Bob Smith", typed: nil, head: "/remove"), .passThrough)
    }

    func testExtraSpacesInTheCommandStillMatch() {
        // Typed "/add  cover " (two spaces); the command start is recorded as "/add cover".
        XCTAssertEqual(resolve("/add  cover hi", typed: nil, head: "/add cover", caretMoved: true, following: ""),
                       .run(.add(name: "cover", text: "hi", length: 14), verified: true))
        XCTAssertEqual(resolve("other\n/add\tcover hi", rest: "\nnext", typed: nil, head: "/add cover", caretMoved: true, following: "\nnext"),
                       .run(.add(name: "cover", text: "hi", length: 13), verified: true))
    }

    // MARK: Unreadable field

    func testUnreadableFieldUsesTypingButNeverDeletes() {
        XCTAssertEqual(resolve(nil, typed: "/add x yes"), .run(.add(name: "x", text: "yes", length: 10), verified: false))
        XCTAssertEqual(resolve(nil, typed: "/remove @bob"), .passThrough)
        XCTAssertEqual(resolve(nil, typed: nil, head: "/add x"), .unknown)
    }
}
