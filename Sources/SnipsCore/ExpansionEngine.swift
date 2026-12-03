import Foundation

/// One keystroke, reduced to what matters for expansion.
public enum KeyInput: Equatable, Sendable {
    /// Characters produced by a keystroke, already composed with any dead key (é, ñ, …).
    case text(String)
    case backspace
    case tab
    case returnKey
    /// Shift-Return or Option-Return: a new line inside the field (chat apps don't send on it).
    case lineBreak
    /// ⌘V. Snips never reads the clipboard; it only notes that unknown text was inserted.
    case paste
    /// Anything that moves the caret or edits text in a way we can't follow:
    /// clicks, arrow keys, ⌘/⌃ shortcuts, app switches, and so on.
    case reset
}

public struct Expansion: Equatable, Sendable {
    public var name: String
    /// Characters already in the text field that must be deleted (the typed trigger).
    public var deleteCount: Int
    /// What to type in their place.
    public var text: String
    /// True when the key that completed the trigger (space, punctuation, Tab, Return) was
    /// held back and must be sent again after the expansion is typed.
    public var replayKey: Bool

    public init(name: String, deleteCount: Int, text: String, replayKey: Bool) {
        self.name = name
        self.deleteCount = deleteCount
        self.text = text
        self.replayKey = replayKey
    }
}

public enum Decision: Equatable, Sendable {
    /// Let the key through untouched.
    case pass
    /// Swallow the key, delete `deleteCount` characters, then type the expansion.
    case expand(Expansion)
    /// Return was pressed on a line that starts with `/add` or `/remove` (or that did, before
    /// the caret moved). Hold the Return key back, work out the command from the field's real
    /// text with `CommandResolver`, then report back with `commandFinished(_:)`.
    ///
    case command(CommandRequest)
}

public struct CommandRequest: Equatable, Sendable {
    /// The line exactly as typed, or nil when keystrokes alone can't tell (something was
    /// pasted, a key was held down, the caret moved, or the line got very long).
    public var typedLine: String?
    /// The start of the command as typed, such as `/add cover` (or `/add` before the name).
    public var head: String
    /// True when Snips lost track of the caret after the command was typed (a click, an arrow
    /// key, another app), so the Return may be on some other line entirely.
    public var caretMoved: Bool
    public init(typedLine: String?, head: String, caretMoved: Bool = false) {
        self.typedLine = typedLine
        self.head = head
        self.caretMoved = caretMoved
    }
}

public enum CommandOutcome: Equatable, Sendable {
    /// The command ran and its text was dealt with.
    case completed
    /// The command was refused. Return again on the same line is let through.
    case rejected
    /// It wasn't a command after all; the Return key was let through.
    case notACommand
    /// It couldn't be checked yet (the app is still preparing). Return again retries it.
    case retryLater
    /// The Return was somewhere else (another app or field). It was let through, and a pending
    /// command stays pending for when the user gets back to it.
    case elsewhere
}

/// Watches the characters typed into the focused text field and decides when to expand a
/// trigger or when Return might run a command.
///
/// Triggers are `/name`. A trigger expands as soon as its last letter is typed, unless it is
/// also the start of a longer trigger or command (`/fn` vs `/fname`); then it expands when the
/// next space, punctuation mark, Tab or Return is typed. A trigger only counts at the start of
/// a word, so URLs and paths such as `and/or` or `example.com/fn` are left alone.
///
/// Commands (`/add name text`, `/remove name`) must be the first thing on a line and run on Return.
public struct ExpansionEngine {
    /// Typed characters remembered for the current line: enough for the longest snippet plus
    /// the `/add name` in front of it.
    public static let maxBufferLength = SnippetText.maxLength + 200

    /// Characters typed since the caret last moved somewhere we can't follow.
    private var buffer: [Character] = []
    /// The character just before `buffer[0]` in the field, or nil when unknown (a new field, a
    /// click, …). Unknown counts as both a word boundary and a line start.
    private var leading: Character?
    private var snippets: [String: String] = [:]
    /// Names that are a prefix of another snippet or command, so they wait for a terminator.
    private var waitsForTerminator: Set<String> = []
    /// The buffer when a command was last refused; Return again on the same text passes through.
    private var rejectedCommand: [Character]?
    /// True when keystrokes alone can't tell what the line contains (paste, held keys).
    private var lineIsUncertain = false
    /// True when a command line grew past `maxBufferLength`, so its start was forgotten.
    private var commandOverflowed = false
    /// The start of a command (`/add cover`) whose line can no longer be followed keystroke by
    /// keystroke: the caret moved, the user switched apps, or text was pasted. The next Return
    /// still counts as that command, so it's checked against the field instead of sent.
    private var pendingHead: String?
    private var pendingSince: Date?
    /// How long a command stays pending after Snips loses track of its line. The app ties a
    /// pending command to its text field, so this is only a backstop.
    public static let pendingCommandLifetime: TimeInterval = 30 * 60
    /// The clock, replaceable in tests.
    var now: () -> Date = Date.init
    /// True once a snippet was expanded on this line. Commands must be typed by hand, so a
    /// snippet whose text happens to start with "/add" can't turn into one.
    private var lineHasExpansion = false

    public init(snippets: [String: String] = [:]) {
        update(snippets: snippets)
    }

    public mutating func update(snippets: [String: String]) {
        self.snippets = snippets
        let words = Set(snippets.keys).union(SnippetName.reserved)
        waitsForTerminator = Set(snippets.keys.filter { name in
            words.contains { $0 != name && $0.hasPrefix(name) }
        })
    }

    /// The caret moved somewhere Snips can't follow (a click, an arrow key, another app). A
    /// command being typed stays pending (see `pendingHead`).
    public mutating func reset() {
        rememberCommandIfTyping()
        buffer.removeAll(keepingCapacity: true)
        leading = nil
        rejectedCommand = nil
        lineIsUncertain = false
        commandOverflowed = false
        lineHasExpansion = false
    }

    /// The app saw something that may have changed the line in a way keystrokes don't show,
    /// such as a held-down key (which can open the accent menu instead of repeating).
    public mutating func markLineUncertain() {
        rememberCommandIfTyping()
        lineIsUncertain = true
    }

    /// Forgets everything, including a pending command.
    private mutating func forgetLine() {
        reset()
        pendingHead = nil
        pendingSince = nil
    }

    private mutating func rememberCommandIfTyping() {
        guard isInCommand(), let head = commandHead() else { return }
        pendingHead = head
        pendingSince = now()
    }

    /// `/add name` (or just `/add` while the name isn't finished) for the command being typed.
    private func commandHead() -> String? {
        guard let slash = lineStartSlash(), let word = CommandParser.commandWord(in: buffer, slash: slash) else {
            return pendingHead
        }
        var index = word.argumentsStart
        while index < buffer.count, buffer[index] == " " || buffer[index] == "\t" { index += 1 }
        let nameStart = index
        while index < buffer.count, !buffer[index].isWhitespace { index += 1 }
        let nameComplete = index > nameStart && index < buffer.count
        return nameComplete ? "/\(word.word) \(String(buffer[nameStart..<index]))" : "/\(word.word)"
    }

    private var hasPendingCommand: Bool {
        guard pendingHead != nil, let since = pendingSince else { return false }
        return now().timeIntervalSince(since) < Self.pendingCommandLifetime
    }

    public mutating func commandFinished(_ outcome: CommandOutcome) {
        switch outcome {
        case .completed, .notACommand:
            forgetLine()
        case .rejected:
            rejectedCommand = buffer
        case .retryLater:
            break
        case .elsewhere:
            reset()
        }
    }

    /// True while the line is a `/add` or `/remove` command being typed.
    public var isTypingCommand: Bool { isInCommand() }

    /// True while a command is being typed or is pending (see `pendingHead`).
    public var hasUnfinishedCommand: Bool { isInCommand() || hasPendingCommand }

    public mutating func handle(_ input: KeyInput) -> Decision {
        switch input {
        case .reset:
            reset()
            return .pass
        case .backspace:
            if buffer.isEmpty {
                leading = nil
            } else {
                buffer.removeLast()
            }
            return .pass
        case .paste:
            // Keep following a command being typed (the field is read back before it runs);
            // otherwise the line's contents are unknown from here on.
            if isInCommand() {
                markLineUncertain()
            } else {
                reset()
            }
            return .pass
        case .lineBreak:
            // Inside a command, a soft line break makes it span lines (the field is read back).
            if isInCommand() {
                markLineUncertain()
                buffer.append("\n")
                return .pass
            }
            return finishLine()
        case .tab:
            return finishLine()
        case .returnKey:
            if let decision = commandOnReturn() { return decision }
            return finishLine()
        case .text(let text):
            return type(Array(text))
        }
    }

    // MARK: Typing

    private mutating func type(_ characters: [Character]) -> Decision {
        guard !characters.isEmpty, !characters.contains(where: \.isNewline) else {
            reset()
            return .pass
        }

        // A space or punctuation mark completes a trigger that was waiting for one.
        if Self.isTerminator(characters[0]), !isInCommand(), let match = triggerAtEnd() {
            let text = snippets[match.name]!
            replaceTrigger(length: match.length, with: Array(text) + characters)
            return .expand(Expansion(name: match.name, deleteCount: match.length, text: text, replayKey: true))
        }

        append(characters)

        guard characters.allSatisfy(SnippetName.isNameCharacter),
              !isInCommand(),
              let match = triggerAtEnd(),
              !waitsForTerminator.contains(match.name),
              characters.count < match.length
        else { return .pass }

        // The key being typed is swallowed, so only the part of the trigger already in the
        // field needs deleting.
        let text = snippets[match.name]!
        replaceTrigger(length: match.length, with: Array(text))
        return .expand(Expansion(
            name: match.name,
            deleteCount: match.length - characters.count,
            text: text,
            replayKey: false
        ))
    }

    /// Updates the line after an expansion: the trigger at the end of the buffer becomes the
    /// snippet text, so Backspace and word boundaries keep working on what's really there.
    private mutating func replaceTrigger(length: Int, with replacement: [Character]) {
        buffer.removeLast(length)
        buffer.append(contentsOf: replacement)
        let overflow = buffer.count - Self.maxBufferLength
        if overflow > 0 {
            leading = buffer[overflow - 1]
            buffer.removeFirst(overflow)
        }
        rejectedCommand = nil
        lineIsUncertain = false
        lineHasExpansion = true
    }

    /// Tab and Return end the line: expand a pending trigger, then forget the line.
    private mutating func finishLine() -> Decision {
        defer { reset() }
        guard !isInCommand(), let match = triggerAtEnd() else { return .pass }
        return .expand(Expansion(
            name: match.name,
            deleteCount: match.length,
            text: snippets[match.name]!,
            replayKey: true
        ))
    }

    private mutating func append(_ characters: [Character]) {
        buffer.append(contentsOf: characters)
        let overflow = buffer.count - Self.maxBufferLength
        if overflow > 0 {
            if isInCommand() {
                rememberCommandIfTyping()
                commandOverflowed = true
            }
            leading = buffer[overflow - 1]
            buffer.removeFirst(overflow)
        }
    }

    // MARK: Triggers

    private static func isTerminator(_ character: Character) -> Bool {
        !SnippetName.isNameCharacter(character) && character != "/"
    }

    /// Characters after which a `/` starts a trigger.
    private static func isBoundary(_ character: Character?) -> Bool {
        guard let character else { return true }
        if character.isWhitespace { return true }
        return "([{\"'“‘«".contains(character)
    }

    /// The snippet whose trigger the buffer ends with, and the trigger's length including the slash.
    private func triggerAtEnd() -> (name: String, length: Int)? {
        var start = buffer.count
        while start > 0, SnippetName.isNameCharacter(buffer[start - 1]) {
            start -= 1
        }
        let nameLength = buffer.count - start
        guard nameLength > 0, nameLength <= SnippetName.maxLength,
              start > 0, buffer[start - 1] == "/"
        else { return nil }

        let slash = start - 1
        guard Self.isBoundary(slash > 0 ? buffer[slash - 1] : leading) else { return nil }

        let name = String(buffer[start...]).lowercased()
        guard snippets[name] != nil else { return nil }
        return (name, nameLength + 1)
    }

    // MARK: Commands

    /// Index of the `/` that starts the line, if the line starts with one.
    private func lineStartSlash() -> Int? {
        guard !lineHasExpansion, leading == nil || leading!.isNewline else { return nil }
        guard let first = buffer.firstIndex(where: { !$0.isWhitespace }), buffer[first] == "/" else {
            return nil
        }
        return first
    }

    /// True while typing a command's arguments, when triggers must not expand.
    private func isInCommand() -> Bool {
        if commandOverflowed { return true }
        guard let slash = lineStartSlash(),
              let word = CommandParser.commandWord(in: buffer, slash: slash)
        else { return false }
        return word.argumentsStart < buffer.count
    }

    private mutating func commandOnReturn() -> Decision? {
        let startsWithCommand = lineStartSlash()
            .flatMap { CommandParser.commandWord(in: buffer, slash: $0) } != nil
        guard startsWithCommand || commandOverflowed || hasPendingCommand else {
            // A command abandoned long ago doesn't count any more.
            pendingHead = nil
            pendingSince = nil
            return nil
        }

        if let rejected = rejectedCommand, rejected == buffer {
            // Second Return on a refused command: the user meant a plain line break.
            forgetLine()
            return .pass
        }
        let head = commandHead() ?? pendingHead ?? "/add"
        if startsWithCommand && !lineIsUncertain && !commandOverflowed {
            return .command(CommandRequest(typedLine: String(buffer), head: head))
        }
        return .command(CommandRequest(
            typedLine: nil,
            head: head,
            caretMoved: !startsWithCommand && !commandOverflowed
        ))
    }
}
