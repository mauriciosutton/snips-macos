import Foundation

/// Rules for snippet names (the part after the slash, e.g. `linkedin` in `/linkedin`).
///
/// Names are case-insensitive and stored lowercased. They may contain ASCII letters,
/// digits, `-` and `_`, so a trigger is always one "word" and can't swallow punctuation.
public enum SnippetName {
    public static let maxLength = 32

    /// Words used by the built-in `/add` and `/remove` commands.
    public static let reserved: Set<String> = ["add", "remove"]

    public enum ValidationError: Error, Equatable, CustomStringConvertible {
        case empty
        case tooLong
        case invalidCharacters
        case reserved(String)

        public var description: String {
            switch self {
            case .empty:
                return "Snippet name can't be empty."
            case .tooLong:
                return "Snippet names can be at most \(SnippetName.maxLength) characters."
            case .invalidCharacters:
                return "Snippet names can only use letters, numbers, - and _."
            case .reserved(let name):
                return "/\(name) is a built-in command. Pick another name."
            }
        }
    }

    /// True for characters that can appear in a snippet name.
    public static func isNameCharacter(_ character: Character) -> Bool {
        guard let ascii = character.asciiValue else { return false }
        switch ascii {
        case UInt8(ascii: "a")...UInt8(ascii: "z"),
             UInt8(ascii: "A")...UInt8(ascii: "Z"),
             UInt8(ascii: "0")...UInt8(ascii: "9"),
             UInt8(ascii: "-"), UInt8(ascii: "_"):
            return true
        default:
            return false
        }
    }

    /// Validates a user-supplied name and returns its canonical (lowercased) form.
    /// A single leading slash is accepted, so `/LinkedIn` and `linkedin` are the same name.
    public static func validate(_ raw: String) -> Result<String, ValidationError> {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.hasPrefix("/") { name.removeFirst() }
        guard !name.isEmpty else { return .failure(.empty) }
        guard name.count <= maxLength else { return .failure(.tooLong) }
        guard name.allSatisfy(isNameCharacter) else { return .failure(.invalidCharacters) }
        let canonical = name.lowercased()
        guard !reserved.contains(canonical) else { return .failure(.reserved(canonical)) }
        return .success(canonical)
    }

    /// The canonical name, or nil when `raw` isn't a valid snippet name.
    public static func normalize(_ raw: String) -> String? {
        try? validate(raw).get()
    }
}

/// Rules for snippet text (what a trigger expands into).
public enum SnippetText {
    public static let maxLength = 10_000

    public enum ValidationError: Error, Equatable, CustomStringConvertible {
        case empty
        case tooLong

        public var description: String {
            switch self {
            case .empty: return "Snippet text can't be empty."
            case .tooLong: return "Snippet text can be at most \(SnippetText.maxLength) characters."
            }
        }
    }

    /// Validates snippet text. Leading/trailing whitespace is significant and kept,
    /// but text made only of whitespace is rejected.
    public static func validate(_ text: String) -> Result<String, ValidationError> {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .failure(.empty) }
        guard text.count <= maxLength else { return .failure(.tooLong) }
        return .success(text)
    }
}
