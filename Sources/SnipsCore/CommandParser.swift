import Foundation

/// Parses `/add name text` and `/remove name`.
///
/// The app parses the line it reads back from the text field itself (see `FieldReader`), so
/// what gets saved and deleted is what's really on screen. The engine uses the same rules to
/// decide when a Return key might be a command.
public enum CommandParser {
    public enum Result: Equatable, Sendable {
        /// Not a Snips command; let the Return key through.
        case notACommand
        /// Looks like a Snips command but can't be run. The message explains why.
        case invalid(String)
        /// `length`: characters from the `/` to the end of the line, i.e. what to delete.
        case add(name: String, text: String, length: Int)
        case remove(name: String, length: Int)
    }

    /// - Parameter line: the text from the start of the line up to the caret.
    public static func parse(_ line: String, snippets: [String: String]) -> Result {
        let characters = Array(line)
        guard let slash = characters.firstIndex(where: { !$0.isWhitespace }),
              let word = commandWord(in: characters, slash: slash)
        else { return .notACommand }

        let length = characters.count - slash
        let arguments = String(characters[word.argumentsStart...])

        switch word.word {
        case "add":
            let trimmed = arguments.drop(while: \.isWhitespace)
            let nameToken = String(trimmed.prefix(while: { !$0.isWhitespace }))
            let text = String(trimmed.dropFirst(nameToken.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !nameToken.isEmpty, !text.isEmpty else {
                return .invalid("To save a snippet, type /add name text and press Return.")
            }
            let name: String
            switch SnippetName.validate(nameToken) {
            case .success(let valid): name = valid
            case .failure(let error): return .invalid(error.description)
            }
            if case .failure(let error) = SnippetText.validate(text) {
                return .invalid(error.description)
            }
            return .add(name: name, text: text, length: length)

        case "remove":
            let tokens = arguments.split(whereSeparator: \.isWhitespace)
            guard !tokens.isEmpty else {
                return .invalid("To delete a snippet, type /remove name and press Return.")
            }
            // Anything else (`/remove @someone` in a chat app) isn't ours to handle.
            guard tokens.count == 1, let name = SnippetName.normalize(String(tokens[0])) else {
                return .notACommand
            }
            guard snippets[name] != nil else {
                return .invalid("There's no /\(name) snippet.")
            }
            return .remove(name: name, length: length)

        default:
            return .notACommand
        }
    }

    /// If `characters[slash]` is a `/` followed by a command word and then whitespace or the end
    /// of the text, returns the word and where its arguments start.
    static func commandWord(in characters: [Character], slash: Int) -> (word: String, argumentsStart: Int)? {
        guard slash < characters.count, characters[slash] == "/" else { return nil }
        var end = slash + 1
        while end < characters.count, SnippetName.isNameCharacter(characters[end]) {
            end += 1
        }
        let word = String(characters[(slash + 1)..<end]).lowercased()
        guard SnippetName.reserved.contains(word) else { return nil }
        guard end == characters.count || characters[end].isWhitespace else { return nil }
        return (word, end)
    }
}
