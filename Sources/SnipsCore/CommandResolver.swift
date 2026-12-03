import Foundation

/// Decides what a Return key on a command line means, from two sources: the text the field
/// itself reports before the caret (the truth, when the app exposes it) and the line as Snips
/// saw it being typed (when it could follow the typing).
///
/// The rule that matters: the Return key is only let through as an ordinary key when the field
/// confirms the line isn't a Snips command. Anything uncertain is refused, never sent.
public enum CommandResolver {
    /// Text before the caret, as read from the field.
    public struct FieldText: Equatable, Sendable {
        public var text: String
        /// True when `text` starts at the beginning of the field (it wasn't cut to a window).
        public var isComplete: Bool
        /// Everything after the caret.
        public var textAfterCaret: String

        /// The rest of the caret's line, after the caret.
        public var restOfLine: String {
            String(textAfterCaret.prefix(while: { !$0.isNewline }))
        }

        public init(text: String, isComplete: Bool, textAfterCaret: String = "") {
            self.text = text
            self.isComplete = isComplete
            self.textAfterCaret = textAfterCaret
        }
    }

    /// A fingerprint of the text that followed a command when it was started: enough to tell
    /// later whether that text is still right after the caret, without keeping the text itself.
    public struct FollowingText: Equatable, Sendable {
        let count: Int
        let hash: Int

        public init(_ text: String) {
            count = text.count
            hash = text.hashValue
        }

        /// True when `text` ends with the fingerprinted text.
        func isSuffix(of text: String) -> Bool {
            text.count >= count && String(text.suffix(count)).hashValue == hash
        }

        /// What comes before the fingerprinted text at the end of `text`.
        func prefix(of text: String) -> Substring {
            text.dropLast(count)
        }
    }

    public enum Resolution: Equatable, Sendable {
        /// Run `command` (an `.add` or `.remove`). When `verified`, the command's text was
        /// confirmed in the field and its `length` characters before the caret may be deleted.
        case run(CommandParser.Result, verified: Bool)
        /// Confirmed not to be a Snips command: let the Return key through.
        case passThrough
        /// Refuse and explain. Nothing is saved or deleted.
        case reject(String)
        /// Neither the field nor the keystrokes say what the line is.
        case unknown
    }

    public static let notFoundMessage = "Snips couldn't find the command in this field, so nothing was saved."
    public static let truncatedMessage = "This field didn't take the whole command (it may have a length limit), so nothing was saved."
    public static let notAtEndMessage = "Put the cursor at the end of the command, then press Return."
    public static let notOnCommandLineMessage = "The cursor isn't on the command's line, so nothing was saved."

    /// - Parameter followingText: what came after the caret in the field when the command was
    ///   started, if Snips could read it then. Used to tell whether the caret is still at the
    ///   command or was moved somewhere below it.
    public static func resolve(
        field: FieldText?,
        request: CommandRequest,
        followingText: FollowingText? = nil,
        snippets: [String: String]
    ) -> Resolution {
        guard let field else {
            // The field can't be read; go by the keystrokes alone and don't delete anything.
            guard let typedLine = request.typedLine else { return .unknown }
            return resolution(for: CommandParser.parse(typedLine, snippets: snippets), verified: false, otherwise: .passThrough)
        }
        let result = resolve(field: field, request: request, followingText: followingText, snippets: snippets)
        // A command must be the whole line; text after the caret would be mixed in or left behind.
        if case .run = result, !field.restOfLine.allSatisfy(\.isWhitespace) {
            return .reject(notAtEndMessage)
        }
        return result
    }

    private static func resolve(
        field: FieldText,
        request: CommandRequest,
        followingText: FollowingText?,
        snippets: [String: String]
    ) -> Resolution {
        guard let typedLine = request.typedLine else {
            // Unknown typing (a paste, a held key, the caret moved): find the command in the
            // field. It may span lines, and must start the way it was typed.
            let block = commandBlock(in: field, head: request.head)
            if request.caretMoved, let block {
                // The caret moved after the command was started. Only accept the command if the
                // caret is exactly at its end: whatever followed the command back then must be
                // right after the caret now, with nothing but whitespace in between. Otherwise the
                // caret is inside the command's text (which would cut it short) or below other
                // text (whose lines aren't the command's).
                let after = field.textAfterCaret
                if let followingText {
                    guard followingText.isSuffix(of: after) else { return .reject(notOnCommandLineMessage) }
                    guard followingText.prefix(of: after).allSatisfy(\.isWhitespace) else { return .reject(notAtEndMessage) }
                } else {
                    // Without knowing what followed, only a single-line command with nothing
                    // after the caret is certain.
                    guard !block.contains(where: \.isNewline) else { return .reject(notOnCommandLineMessage) }
                    guard after.allSatisfy(\.isWhitespace) else { return .reject(notAtEndMessage) }
                }
            }
            guard let block else {
                // After the caret moved, a field with no trace of the command means the user
                // is somewhere else now, and this Return is an ordinary one.
                let traceOfCommand = showsCommand(field.text, head: request.head)
                return request.caretMoved && !traceOfCommand ? .passThrough : .reject(notFoundMessage)
            }
            // A line starting with "/remove" that isn't ours (Slack's "/remove @Bob Smith") goes through.
            return resolution(for: CommandParser.parse(block, snippets: snippets), verified: true, otherwise: .passThrough)
        }

        let line = currentLine(of: field.text)
        let typedCommand = String(typedLine.drop(while: isIndent))
        if line.hasSuffix(typedCommand) {
            // The field shows exactly what was typed (possibly after text Snips didn't see,
            // which makes it not a command).
            return resolution(for: CommandParser.parse(line, snippets: snippets), verified: true, otherwise: .passThrough)
        }
        let shownCommand = String(line.drop(while: isIndent))
        if typedCommand.hasPrefix(shownCommand) {
            // The field holds only the beginning of what was typed.
            return .reject(truncatedMessage)
        }
        // The app changed the text as it was typed (autocorrect, smart punctuation, the accent
        // menu). What's on screen is what counts.
        return resolution(for: CommandParser.parse(line, snippets: snippets), verified: true, otherwise: .reject(notFoundMessage))
    }

    private static func resolution(
        for parsed: CommandParser.Result,
        verified: Bool,
        otherwise: Resolution
    ) -> Resolution {
        switch parsed {
        case .notACommand: return otherwise
        case .invalid(let message): return .reject(message)
        case .add, .remove: return .run(parsed, verified: verified)
        }
    }

    /// Lowercases and collapses runs of spaces and tabs, so `/add  Cover` matches `/add cover`.
    static func normalized<S: StringProtocol>(_ text: S) -> String {
        var result = ""
        var lastWasIndent = false
        for character in text.lowercased() {
            if isIndent(character) {
                if !lastWasIndent { result.append(" ") }
                lastWasIndent = true
            } else {
                result.append(character)
                lastWasIndent = false
            }
        }
        return result
    }

    /// True when `text` shows the command that starts with `head` (`/add cover`) anywhere.
    public static func showsCommand(_ text: String, head: String) -> Bool {
        normalized(text).contains(normalized(head))
    }

    private static func isIndent(_ character: Character) -> Bool {
        character == " " || character == "\t"
    }

    /// The text after the last line break.
    public static func currentLine(of text: String) -> String {
        guard let lineBreak = text.lastIndex(where: \.isNewline) else { return text }
        return String(text[text.index(after: lineBreak)...])
    }

    /// The text from the start of the nearest line that begins with `/add` or `/remove` up to
    /// the caret, provided that line begins with `head` (the command as typed). Nil if there's no
    /// such line in the text Snips could read, or if it's ambiguous which line was meant.
    static func commandBlock(in field: FieldText, head: String) -> String? {
        let characters = Array(field.text)
        let wanted = normalized(head)
        var end = characters.count
        while true {
            var lineStart = end
            while lineStart > 0, !characters[lineStart - 1].isNewline {
                lineStart -= 1
            }
            // A line cut off by the read window doesn't really start there.
            if lineStart > 0 || field.isComplete,
               let slash = characters[lineStart...].firstIndex(where: { !isIndent($0) }),
               CommandParser.commandWord(in: characters, slash: slash) != nil {
                // The nearest command line must be the one that was typed.
                let lowered = normalized(String(characters[slash...]))
                guard lowered.hasPrefix(wanted) else { return nil }
                let afterHead = lowered.dropFirst(wanted.count)
                guard afterHead.first.map(\.isWhitespace) ?? true else { return nil }
                // The same command start further down (typed after other text) makes it
                // impossible to tell which one was meant.
                if afterHead.contains(wanted) { return nil }
                return String(characters[lineStart...])
            }
            guard lineStart > 0 else { return nil }
            end = lineStart - 1
        }
    }
}
