import Foundation

/// Snippets persisted as a small, hand-editable JSON file:
///
/// ```json
/// {
///   "snippets" : {
///     "linkedin" : "https://www.linkedin.com/in/you",
///     "phone" : "+1 555 123 4567"
///   },
///   "version" : 1
/// }
/// ```
///
/// The file on disk is the source of truth. Before every change the store checks whether the
/// file changed since it was read and, if so, reads it again, so edits made elsewhere are never
/// overwritten. A file that can't be parsed is moved aside before being replaced; a file that
/// can't be read at all is never written over.
///
/// Not thread-safe: use an instance from one thread (the app uses the main thread). The static
/// `readDisk(_:)` may be called from any thread.
public final class SnippetStore {
    public enum StoreError: Error, CustomStringConvertible {
        case invalidName(SnippetName.ValidationError)
        case invalidText(SnippetText.ValidationError)
        /// The file exists but can't be read, so writing would risk destroying it.
        case fileUnavailable(String)
        case writeFailed(String)

        public var description: String {
            switch self {
            case .invalidName(let error): return error.description
            case .invalidText(let error): return error.description
            case .fileUnavailable(let reason): return "Can't read the snippets file, so nothing was saved. \(reason)"
            case .writeFailed(let reason): return "Couldn't save snippets: \(reason)"
            }
        }
    }

    public enum LoadResult: Equatable, Sendable {
        /// The file was read; `ignored` counts entries skipped because their name or text is invalid.
        case loaded(count: Int, ignored: Int)
        /// No file yet (first run).
        case missing
        /// The file exists but couldn't be read. Previously loaded snippets are kept. Worth retrying.
        case unreadable(String)
        /// The file was read but isn't valid snippet JSON. Previously loaded snippets are kept.
        case invalid(String)
    }

    public enum SetResult: Equatable, Sendable {
        case added
        case updated
        case unchanged
    }

    /// Identifies a version of the file without reading it.
    public struct FileSignature: Equatable, Sendable {
        public var modified: Date?
        public var size: UInt64?
        public var inode: UInt64?
    }

    /// The result of reading the file, separated from applying it so the read can happen off
    /// the main thread.
    public enum DiskState: Equatable, Sendable {
        case missing
        /// The path is a symlink whose target doesn't exist (e.g. an unmounted synced folder).
        case danglingLink
        case unreadable(String)
        case contents(Data, FileSignature?)
    }

    public static let currentVersion = 1

    public let fileURL: URL

    /// Active snippets: canonical name → text.
    public private(set) var snippets: [String: String] = [:]

    /// Entries from the file that can't be used (bad name, empty text, a second spelling of the
    /// same name). They're written back so a hand edit is never silently lost.
    private var preserved: [String: String] = [:]

    public private(set) var lastLoadResult: LoadResult = .missing

    /// Signature of the file as of the last successful read or write (nil: there was no file).
    private var knownSignature: FileSignature?

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// `~/Library/Application Support/Snips/snippets.json`
    public static func defaultFileURL(fileManager: FileManager = .default) -> URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base
            .appendingPathComponent("Snips", isDirectory: true)
            .appendingPathComponent("snippets.json", isDirectory: false)
    }

    public var sortedNames: [String] { snippets.keys.sorted() }

    // MARK: Reading

    /// Reads the file. Safe to call from any thread.
    public static func readDisk(_ url: URL) -> DiskState {
        let fileManager = FileManager.default
        // The file, or the Snips folder holding it, may be a link to a place that isn't there
        // right now (an unmounted drive or synced folder). That's not the same as "no snippets".
        for candidate in [url, url.deletingLastPathComponent()] {
            let isLink = (try? candidate.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true
            if isLink, !fileManager.fileExists(atPath: candidate.path) {
                return .danglingLink
            }
        }
        let target = url.resolvingSymlinksInPath()
        let signature = signature(of: target)
        do {
            return .contents(try Data(contentsOf: target), signature)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return .missing
        } catch {
            return .unreadable(error.localizedDescription)
        }
    }

    public static func signature(of url: URL) -> FileSignature? {
        let path = url.resolvingSymlinksInPath().path
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        return FileSignature(
            modified: attributes[.modificationDate] as? Date,
            size: (attributes[.size] as? NSNumber)?.uint64Value,
            inode: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
        )
    }

    /// True when the file should be read again: it changed since it was last read or written,
    /// or the last attempt to read it failed for a reason that may go away.
    public var needsReload: Bool {
        Self.needsReload(currentSignature: Self.signature(of: fileURL), known: reloadCheck)
    }

    /// What `needsReload` compares against, so the file check itself can run off the main thread.
    public struct ReloadCheck: Sendable {
        let knownSignature: FileSignature?
        let retry: Bool
    }

    public var reloadCheck: ReloadCheck {
        if case .unreadable = lastLoadResult { return ReloadCheck(knownSignature: knownSignature, retry: true) }
        return ReloadCheck(knownSignature: knownSignature, retry: false)
    }

    /// Thread-safe: compare a freshly taken file signature with a `reloadCheck` snapshot.
    public static func needsReload(currentSignature: FileSignature?, known: ReloadCheck) -> Bool {
        known.retry || currentSignature != known.knownSignature
    }

    @discardableResult
    public func reload() -> LoadResult {
        apply(Self.readDisk(fileURL))
    }

    /// Applies a `readDisk` result. Ignored (returning the previous result) if the file changed
    /// again since it was read; the next check will pick that up.
    @discardableResult
    public func apply(_ state: DiskState) -> LoadResult {
        if case .contents(_, let signature) = state, signature != Self.signature(of: fileURL) {
            return lastLoadResult
        }
        let result: LoadResult
        switch state {
        case .missing:
            snippets = [:]
            preserved = [:]
            knownSignature = nil
            result = .missing
        case .danglingLink:
            result = .unreadable("snippets.json is a link to a file that doesn't exist right now.")
        case .unreadable(let reason):
            result = .unreadable(reason)
        case .contents(let data, let signature):
            knownSignature = signature
            if let entries = Self.decode(data) {
                absorb(entries)
                result = .loaded(count: snippets.count, ignored: preserved.count)
            } else {
                result = .invalid("snippets.json isn't valid JSON in the format Snips expects.")
            }
        }
        lastLoadResult = result
        return result
    }

    private func absorb(_ entries: [String: String]) {
        var active: [String: String] = [:]
        var kept: [String: String] = [:]
        // Sorted so the outcome is deterministic when two keys differ only by case.
        for key in entries.keys.sorted() {
            let text = entries[key]!
            guard let name = SnippetName.normalize(key), case .success = SnippetText.validate(text) else {
                kept[key] = text
                continue
            }
            if active[name] == nil {
                active[name] = text
            } else {
                // A second spelling of the same name ("LinkedIn" and "linkedin"). Keep it under a
                // name that can't be a trigger, so it's visible in the file but never wins.
                var renamed = "\(key) (duplicate)"
                var counter = 2
                while entries[renamed] != nil || kept[renamed] != nil {
                    renamed = "\(key) (duplicate \(counter))"
                    counter += 1
                }
                kept[renamed] = text
            }
        }
        snippets = active
        preserved = kept
    }

    private struct FileFormat: Codable {
        var version: Int
        var snippets: [String: String]
    }

    /// Accepts the versioned format, or a bare `{"name": "text"}` object for convenience.
    private static func decode(_ data: Data) -> [String: String]? {
        let decoder = JSONDecoder()
        if let file = try? decoder.decode(FileFormat.self, from: data) {
            return file.snippets
        }
        return try? decoder.decode([String: String].self, from: data)
    }

    // MARK: Editing

    @discardableResult
    public func set(name rawName: String, text: String) throws -> SetResult {
        let name: String
        switch SnippetName.validate(rawName) {
        case .success(let valid): name = valid
        case .failure(let error): throw StoreError.invalidName(error)
        }
        if case .failure(let error) = SnippetText.validate(text) {
            throw StoreError.invalidText(error)
        }

        try syncBeforeWriting()
        let previous = snippets[name]
        if previous == text { return .unchanged }
        var updated = snippets
        updated[name] = text
        try write(updated)
        return previous == nil ? .added : .updated
    }

    /// Renames a snippet and sets its text in one write, so a failure can't leave both names.
    public func rename(_ rawOldName: String, to rawNewName: String, text: String) throws {
        guard let oldName = SnippetName.normalize(rawOldName) else {
            throw StoreError.invalidName(.invalidCharacters)
        }
        let newName: String
        switch SnippetName.validate(rawNewName) {
        case .success(let valid): newName = valid
        case .failure(let error): throw StoreError.invalidName(error)
        }
        if case .failure(let error) = SnippetText.validate(text) {
            throw StoreError.invalidText(error)
        }
        try syncBeforeWriting()
        var updated = snippets
        updated[oldName] = nil
        updated[newName] = text
        try write(updated)
    }

    /// Removes a snippet. Returns false when no snippet has that name.
    @discardableResult
    public func remove(name rawName: String) throws -> Bool {
        guard let name = SnippetName.normalize(rawName) else { return false }
        try syncBeforeWriting()
        guard snippets[name] != nil else { return false }
        var updated = snippets
        updated[name] = nil
        try write(updated)
        return true
    }

    /// Writes the current snippets if there's no file yet, so it can be opened in an editor.
    public func createFileIfMissing() throws {
        switch Self.readDisk(fileURL) {
        case .missing:
            try write(snippets)
        case .danglingLink:
            throw StoreError.fileUnavailable("snippets.json is a link to a file that doesn't exist right now.")
        case .unreadable, .contents:
            return
        }
    }

    // MARK: Writing

    /// Makes sure the in-memory snippets reflect the file before it's replaced.
    private func syncBeforeWriting() throws {
        let upToDate: Bool
        switch lastLoadResult {
        case .loaded, .missing: upToDate = Self.signature(of: fileURL) == knownSignature
        case .unreadable, .invalid: upToDate = false
        }
        if upToDate { return }

        switch Self.readDisk(fileURL) {
        case .missing:
            snippets = [:]
            preserved = [:]
            knownSignature = nil
            lastLoadResult = .missing
        case .danglingLink:
            throw StoreError.fileUnavailable("snippets.json is a link to a file that doesn't exist right now.")
        case .unreadable(let reason):
            throw StoreError.fileUnavailable(reason)
        case .contents(let data, let signature):
            if let entries = Self.decode(data) {
                absorb(entries)
                knownSignature = signature
                lastLoadResult = .loaded(count: snippets.count, ignored: preserved.count)
            } else {
                // Can't merge with a broken file, so keep it safe and build on the last good copy.
                try backUpBrokenFile()
            }
        }
    }

    private func write(_ active: [String: String]) throws {
        let fileManager = FileManager.default
        // Write through a symlink instead of replacing it.
        let target = fileURL.resolvingSymlinksInPath()

        // Unusable entries are written back, except ones a real snippet now replaces.
        let kept = preserved.filter { key, _ in
            guard let name = SnippetName.normalize(key) else { return true }
            return active[name] == nil
        }
        var entries = kept
        for (name, text) in active { entries[name] = text }

        do {
            try fileManager.createDirectory(
                at: target.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(FileFormat(version: Self.currentVersion, snippets: entries))
            try data.write(to: target, options: [.atomic])
            // Snippets often hold personal details, so keep the file private to this user.
            try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        } catch {
            throw StoreError.writeFailed(error.localizedDescription)
        }

        snippets = active
        preserved = kept
        knownSignature = Self.signature(of: target)
        lastLoadResult = .loaded(count: active.count, ignored: kept.count)
    }

    /// Moves an unparseable file aside (`snippets.broken-<date>.json`) so nothing in it is lost.
    private func backUpBrokenFile() throws {
        let target = fileURL.resolvingSymlinksInPath()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: Date())
        let folder = target.deletingLastPathComponent()
        var backup = folder.appendingPathComponent("snippets.broken-\(stamp).json")
        var counter = 2
        while FileManager.default.fileExists(atPath: backup.path) {
            backup = folder.appendingPathComponent("snippets.broken-\(stamp)-\(counter).json")
            counter += 1
        }
        do {
            try FileManager.default.copyItem(at: target, to: backup)
        } catch {
            throw StoreError.fileUnavailable("Couldn't back up the broken file first: \(error.localizedDescription)")
        }
    }
}
