import XCTest
@testable import SnipsCore

final class SnippetStoreTests: XCTestCase {
    private var directory: URL!
    private var fileURL: URL { directory.appendingPathComponent("Snips/snippets.json") }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SnipsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func write(_ json: String) throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try json.write(to: fileURL, atomically: true, encoding: .utf8)
    }

    private func fileContents() throws -> String {
        try String(contentsOf: fileURL, encoding: .utf8)
    }

    func testMissingFileIsEmpty() {
        let store = SnippetStore(fileURL: fileURL)
        XCTAssertEqual(store.reload(), .missing)
        XCTAssertTrue(store.snippets.isEmpty)
    }

    func testAddUpdateRemoveRoundTrip() throws {
        let store = SnippetStore(fileURL: fileURL)
        store.reload()
        XCTAssertEqual(try store.set(name: "LinkedIn", text: "https://www.linkedin.com/in/jane"), .added)
        XCTAssertEqual(try store.set(name: "linkedin", text: "https://www.linkedin.com/in/jane"), .unchanged)
        XCTAssertEqual(try store.set(name: "/linkedin", text: "https://www.linkedin.com/in/jane-doe"), .updated)
        XCTAssertEqual(try store.set(name: "phone", text: "555"), .added)

        let reopened = SnippetStore(fileURL: fileURL)
        XCTAssertEqual(reopened.reload(), .loaded(count: 2, ignored: 0))
        XCTAssertEqual(reopened.snippets, [
            "linkedin": "https://www.linkedin.com/in/jane-doe",
            "phone": "555",
        ])

        XCTAssertTrue(try reopened.remove(name: "PHONE"))
        XCTAssertFalse(try reopened.remove(name: "phone"))
        let again = SnippetStore(fileURL: fileURL)
        again.reload()
        XCTAssertEqual(again.snippets, ["linkedin": "https://www.linkedin.com/in/jane-doe"])
    }

    func testFileIsReadableJsonWithUnescapedSlashes() throws {
        let store = SnippetStore(fileURL: fileURL)
        try store.set(name: "site", text: "https://example.com/a")
        let contents = try fileContents()
        XCTAssertTrue(contents.contains("\"site\" : \"https://example.com/a\""), contents)
        XCTAssertTrue(contents.contains("\"version\" : 1"), contents)
    }

    func testFileAndFolderArePrivate() throws {
        let store = SnippetStore(fileURL: fileURL)
        try store.set(name: "phone", text: "555")
        let fileAttributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        XCTAssertEqual((fileAttributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let folderAttributes = try FileManager.default.attributesOfItem(
            atPath: fileURL.deletingLastPathComponent().path
        )
        XCTAssertEqual((folderAttributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
    }

    func testRejectsInvalidNamesAndText() {
        let store = SnippetStore(fileURL: fileURL)
        XCTAssertThrowsError(try store.set(name: "bad name", text: "x"))
        XCTAssertThrowsError(try store.set(name: "add", text: "x"))
        XCTAssertThrowsError(try store.set(name: "ok", text: "   "))
        XCTAssertThrowsError(try store.set(name: "ok", text: String(repeating: "x", count: SnippetText.maxLength + 1)))
        XCTAssertTrue(store.snippets.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func testReadsBareDictionaryAndNormalizesNames() throws {
        try write(#"{"LinkedIn": "https://x", "fn": "Jane"}"#)
        let store = SnippetStore(fileURL: fileURL)
        XCTAssertEqual(store.reload(), .loaded(count: 2, ignored: 0))
        XCTAssertEqual(store.snippets, ["linkedin": "https://x", "fn": "Jane"])
    }

    func testInvalidEntriesAreIgnoredButKeptOnSave() throws {
        try write(#"{"version": 1, "snippets": {"bad name": "kept", "empty": "", "ok": "fine"}}"#)
        let store = SnippetStore(fileURL: fileURL)
        XCTAssertEqual(store.reload(), .loaded(count: 1, ignored: 2))
        XCTAssertEqual(store.snippets, ["ok": "fine"])

        try store.set(name: "new", text: "value")
        let contents = try fileContents()
        XCTAssertTrue(contents.contains("\"bad name\" : \"kept\""), contents)
        XCTAssertTrue(contents.contains("\"empty\" : \"\""), contents)
        XCTAssertTrue(contents.contains("\"new\" : \"value\""), contents)
    }

    func testUnreadableFileKeepsPreviousSnippets() throws {
        let store = SnippetStore(fileURL: fileURL)
        try store.set(name: "fn", text: "Jane")
        try write("{ this is not json")
        guard case .invalid = store.reload() else { return XCTFail("expected invalid") }
        XCTAssertEqual(store.snippets, ["fn": "Jane"])
    }

    func testSavingOverUnreadableFileBacksItUpFirst() throws {
        try write("{ my precious hand edits")
        let store = SnippetStore(fileURL: fileURL)
        guard case .invalid = store.reload() else { return XCTFail("expected invalid") }
        try store.set(name: "fn", text: "Jane")

        let folder = fileURL.deletingLastPathComponent()
        let backups = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { $0.hasPrefix("snippets.broken-") }
        XCTAssertEqual(backups.count, 1)
        let backup = try String(contentsOf: folder.appendingPathComponent(backups[0]), encoding: .utf8)
        XCTAssertEqual(backup, "{ my precious hand edits")

        let reopened = SnippetStore(fileURL: fileURL)
        reopened.reload()
        XCTAssertEqual(reopened.snippets, ["fn": "Jane"])
    }

    func testSavingThroughSymlinkKeepsTheLink() throws {
        let real = directory.appendingPathComponent("synced/snippets.json")
        try FileManager.default.createDirectory(at: real.deletingLastPathComponent(), withIntermediateDirectories: true)
        try #"{"fn": "Jane"}"#.write(to: real, atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: fileURL, withDestinationURL: real)

        let store = SnippetStore(fileURL: fileURL)
        store.reload()
        try store.set(name: "phone", text: "555")

        let destination = try FileManager.default.destinationOfSymbolicLink(atPath: fileURL.path)
        XCTAssertEqual(destination, real.path)
        let contents = try String(contentsOf: real, encoding: .utf8)
        XCTAssertTrue(contents.contains("\"phone\" : \"555\""))
    }

    func testFailedWriteLeavesSnippetsUnchanged() throws {
        // A file where the folder should be makes the write fail.
        let blocker = directory.appendingPathComponent("Blocked")
        try "x".write(to: blocker, atomically: true, encoding: .utf8)
        let store = SnippetStore(fileURL: blocker.appendingPathComponent("snippets.json"))
        XCTAssertThrowsError(try store.set(name: "fn", text: "Jane"))
        XCTAssertTrue(store.snippets.isEmpty)
    }
}

extension SnippetStoreTests {
    func testUnreadableFileIsNeverOverwritten() throws {
        try write(#"{"fn": "Jane", "phone": "555"}"#)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: fileURL.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path) }

        let store = SnippetStore(fileURL: fileURL)
        guard case .unreadable = store.reload() else { return XCTFail("expected unreadable") }
        XCTAssertTrue(store.needsReload, "an unreadable file is retried")
        XCTAssertThrowsError(try store.set(name: "email", text: "a@b.c")) { error in
            guard case SnippetStore.StoreError.fileUnavailable = error else { return XCTFail("\(error)") }
        }

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        XCTAssertEqual(try fileContents(), #"{"fn": "Jane", "phone": "555"}"#)
        XCTAssertEqual(store.reload(), .loaded(count: 2, ignored: 0))
        try store.set(name: "email", text: "a@b.c")
        XCTAssertEqual(store.snippets.count, 3)
    }

    func testDanglingSymlinkIsAnErrorNotAnEmptyFile() throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let missing = directory.appendingPathComponent("unmounted/snippets.json")
        try FileManager.default.createSymbolicLink(at: fileURL, withDestinationURL: missing)

        let store = SnippetStore(fileURL: fileURL)
        guard case .unreadable = store.reload() else { return XCTFail("expected unreadable") }
        XCTAssertThrowsError(try store.set(name: "fn", text: "Jane"))
        XCTAssertThrowsError(try store.createFileIfMissing())
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: fileURL.path), missing.path)
    }

    func testDanglingFolderSymlinkIsAnErrorNotAnEmptyFile() throws {
        let folder = fileURL.deletingLastPathComponent()
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: directory.appendingPathComponent("unmounted"))
        let store = SnippetStore(fileURL: fileURL)
        guard case .unreadable = store.reload() else { return XCTFail("expected unreadable") }
        XCTAssertThrowsError(try store.set(name: "fn", text: "Jane"))
    }

    func testRenameIsOneChange() throws {
        let store = SnippetStore(fileURL: fileURL)
        try store.set(name: "li", text: "old")
        try store.rename("li", to: "LinkedIn", text: "new")
        let reopened = SnippetStore(fileURL: fileURL)
        reopened.reload()
        XCTAssertEqual(reopened.snippets, ["linkedin": "new"])
        XCTAssertThrowsError(try store.rename("linkedin", to: "bad name", text: "x"))
        XCTAssertEqual(store.snippets, ["linkedin": "new"])
    }

    func testChangesMadeElsewhereAreMergedBeforeWriting() throws {
        let store = SnippetStore(fileURL: fileURL)
        try store.set(name: "a", text: "1")
        // Another editor adds a snippet; the store hasn't reloaded yet.
        try write(#"{"version": 1, "snippets": {"a": "1", "b": "2"}}"#)
        XCTAssertTrue(store.needsReload)
        try store.set(name: "c", text: "3")

        let reopened = SnippetStore(fileURL: fileURL)
        reopened.reload()
        XCTAssertEqual(reopened.snippets, ["a": "1", "b": "2", "c": "3"])
    }

    func testFileDeletedElsewhereIsTheTruth() throws {
        let store = SnippetStore(fileURL: fileURL)
        try store.set(name: "a", text: "1")
        try FileManager.default.removeItem(at: fileURL)
        try store.set(name: "b", text: "2")
        XCTAssertEqual(store.snippets, ["b": "2"])
    }

    func testSecondSpellingOfANameIsKeptButNeverComesBack() throws {
        try write(#"{"LinkedIn": "new", "linkedin": "old"}"#)
        let store = SnippetStore(fileURL: fileURL)
        XCTAssertEqual(store.reload(), .loaded(count: 1, ignored: 1))
        XCTAssertEqual(store.snippets, ["linkedin": "new"])

        try store.set(name: "fn", text: "Jane")
        var contents = try fileContents()
        XCTAssertTrue(contents.contains(#""linkedin (duplicate)" : "old""#), contents)
        XCTAssertTrue(contents.contains(#""linkedin" : "new""#), contents)

        try store.remove(name: "linkedin")
        let reopened = SnippetStore(fileURL: fileURL)
        reopened.reload()
        XCTAssertNil(reopened.snippets["linkedin"], "the old spelling must not come back")
        contents = try fileContents()
        XCTAssertTrue(contents.contains(#""linkedin (duplicate)" : "old""#), contents)
    }

    func testUnusableEntryReplacedByARealSnippetIsDropped() throws {
        try write(#"{"fn": ""}"#)
        let store = SnippetStore(fileURL: fileURL)
        XCTAssertEqual(store.reload(), .loaded(count: 0, ignored: 1))
        try store.set(name: "fn", text: "Jane")
        try store.remove(name: "fn")
        XCTAssertFalse(try fileContents().contains("\"fn\""))
    }

    func testNeedsReloadTracksTheFile() throws {
        let store = SnippetStore(fileURL: fileURL)
        XCTAssertEqual(store.reload(), .missing)
        XCTAssertFalse(store.needsReload)
        try store.set(name: "a", text: "1")
        XCTAssertFalse(store.needsReload, "its own writes don't count as changes")
        try write(#"{"a": "2"}"#)
        XCTAssertTrue(store.needsReload)
        store.reload()
        XCTAssertFalse(store.needsReload)
        XCTAssertEqual(store.snippets, ["a": "2"])
    }

    func testStaleReadIsIgnored() throws {
        let store = SnippetStore(fileURL: fileURL)
        try write(#"{"a": "old"}"#)
        let stale = SnippetStore.readDisk(fileURL)
        try write(#"{"a": "newer", "b": "x"}"#)
        store.apply(stale)
        XCTAssertTrue(store.snippets.isEmpty)
        store.reload()
        XCTAssertEqual(store.snippets, ["a": "newer", "b": "x"])
    }
}

final class SnippetNameTests: XCTestCase {
    func testValidation() {
        XCTAssertEqual(SnippetName.normalize("/LinkedIn"), "linkedin")
        XCTAssertEqual(SnippetName.normalize(" fn "), "fn")
        XCTAssertEqual(SnippetName.normalize("first_name-2"), "first_name-2")
        XCTAssertNil(SnippetName.normalize(""))
        XCTAssertNil(SnippetName.normalize("/"))
        XCTAssertNil(SnippetName.normalize("two words"))
        XCTAssertNil(SnippetName.normalize("e.mail"))
        XCTAssertNil(SnippetName.normalize("Add"))
        XCTAssertEqual(SnippetName.validate("remove"), .failure(.reserved("remove")))
        XCTAssertEqual(SnippetName.validate(String(repeating: "a", count: 33)), .failure(.tooLong))
    }
}

final class KeyClassifierTests: XCTestCase {
    private typealias Code = KeyClassifier.KeyCode

    func testSpecialKeys() {
        XCTAssertEqual(KeyClassifier.classify(keyCode: Code.delete, modifiers: [], characters: nil), .input(.backspace))
        XCTAssertEqual(KeyClassifier.classify(keyCode: Code.delete, modifiers: .option, characters: nil), .input(.reset))
        XCTAssertEqual(KeyClassifier.classify(keyCode: Code.returnKey, modifiers: [], characters: nil), .input(.returnKey))
        XCTAssertEqual(KeyClassifier.classify(keyCode: Code.returnKey, modifiers: .shift, characters: nil), .input(.lineBreak))
        XCTAssertEqual(KeyClassifier.classify(keyCode: Code.returnKey, modifiers: .option, characters: nil), .input(.lineBreak))
        XCTAssertEqual(KeyClassifier.classify(keyCode: Code.keypadEnter, modifiers: [], characters: nil), .input(.returnKey))
        XCTAssertEqual(KeyClassifier.classify(keyCode: Code.tab, modifiers: [], characters: nil), .input(.tab))
        XCTAssertEqual(KeyClassifier.classify(keyCode: Code.tab, modifiers: .shift, characters: nil), .input(.reset))
        XCTAssertEqual(KeyClassifier.classify(keyCode: Code.leftArrow, modifiers: [], characters: nil), .input(.reset))
        XCTAssertEqual(KeyClassifier.classify(keyCode: Code.forwardDelete, modifiers: [], characters: nil), .input(.reset))
        XCTAssertEqual(KeyClassifier.classify(keyCode: 122, modifiers: [], characters: nil), .input(.reset)) // F1
    }

    func testShortcuts() {
        XCTAssertEqual(KeyClassifier.classify(keyCode: 9, modifiers: .command, characters: "v"), .paste)
        XCTAssertEqual(KeyClassifier.classify(keyCode: 9, modifiers: [.command, .shift, .option], characters: "V"), .paste)
        XCTAssertEqual(KeyClassifier.classify(keyCode: 47, modifiers: .command, characters: "v"), .paste) // Dvorak
        XCTAssertEqual(KeyClassifier.classify(keyCode: 9, modifiers: [.command, .control], characters: "v"), .input(.reset))
        XCTAssertEqual(KeyClassifier.classify(keyCode: 6, modifiers: .command, characters: "z"), .input(.reset))
        XCTAssertEqual(KeyClassifier.classify(keyCode: 0, modifiers: .control, characters: "a"), .input(.reset))
    }

    func testCharacterKeys() {
        XCTAssertEqual(KeyClassifier.classify(keyCode: 0, modifiers: [], characters: "a"), .characters)
        XCTAssertEqual(KeyClassifier.classify(keyCode: 49, modifiers: .option, characters: " "), .characters)
        XCTAssertEqual(KeyClassifier.input(forCharacters: "a"), .text("a"))
        XCTAssertEqual(KeyClassifier.input(forCharacters: "é"), .text("é"))
        XCTAssertEqual(KeyClassifier.input(forCharacters: ""), .reset)
        XCTAssertEqual(KeyClassifier.input(forCharacters: "\u{1B}"), .reset)
        XCTAssertEqual(KeyClassifier.input(forCharacters: "\u{F704}"), .reset)
    }
}
