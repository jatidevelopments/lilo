import AppKit
import XCTest
@testable import Lilo

final class JanisNoteDocumentTests: XCTestCase {
    func withVault(_ run: (JanisNotes) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try run(JanisNotes(root: root))
    }

    func testDocumentReferenceRoundTripsAndWikilinkResolves() throws {
        try withVault { vault in
            try Data("Hello".utf8).write(to: vault.root.appendingPathComponent("Road map #1.md"))
            XCTAssertEqual(JanisNotes.path(JanisNotes.reference("Road map #1.md")), "Road map #1.md")
            XCTAssertEqual(vault.resolveLink("Road map #1.md", from: "Index.md"), nil)
            try Data().write(to: vault.root.appendingPathComponent("Road map.md"))
            XCTAssertEqual(vault.resolveLink("Road map#Milestones", from: "Index.md"), "Road map.md")
        }
    }

    func testEditingChecksContentAndReplacementIdentity() throws {
        try withVault { vault in
            let path = "Note.md"
            let file = vault.root.appendingPathComponent(path)
            try Data("base".utf8).write(to: file)
            let base = try vault.read(path)
            let edited = try vault.save("edited", path: path, base: base)
            XCTAssertEqual(edited.text, "edited")
            try FileManager.default.moveItem(at: file, to: vault.root.appendingPathComponent("Moved.md"))
            XCTAssertThrowsError(try vault.save("draft", path: path, base: edited)) { error in
                XCTAssertEqual(error as? JanisNotes.Failure, .conflict)
            }
            try Data("edited".utf8).write(to: file)
            XCTAssertThrowsError(try vault.save("draft", path: path, base: edited)) { error in
                XCTAssertEqual(error as? JanisNotes.Failure, .conflict)
            }
            XCTAssertEqual(try vault.read(path).text, "edited")
        }
    }

    @MainActor
    func testRestoredDocumentKeepsDraftSeparateAfterRename() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = JanisNotes(root: root)
        let path = "Journal.md"
        let file = vault.root.appendingPathComponent(path)
        try Data("base".utf8).write(to: file)
        let spaceId = UUID()
        let tab = Tab(url: JanisNotes.reference(path), title: "Journal", spaceId: spaceId, kind: .document)
        let suite = "JanisNotesFixture.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let view = JanisNoteView(store: vault, path: path, tabId: tab.id, drafts: defaults) { _ in }
        for _ in 0..<100 where noteEditor(view) == nil { try await Task.sleep(for: .milliseconds(10)) }
        let editor = try XCTUnwrap(noteEditor(view))
        editor.string = "unsaved draft"
        view.textDidChange(Notification(name: NSText.didChangeNotification, object: editor))
        for _ in 0..<100 where defaults.data(forKey: "janisNoteDraft.\(tab.id.uuidString)") == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        try FileManager.default.moveItem(at: file, to: vault.root.appendingPathComponent("Renamed.md"))

        let stored = try JSONDecoder().decode(StoredTab.self, from: JSONEncoder().encode(StoredTab(tab)))
        let restored = Tab(stored, spaceId: spaceId, groupId: nil)
        XCTAssertEqual(restored.kind, .document)
        XCTAssertFalse(JanisAgentPolicy.hasPageEngine(restored))
        let restoredPath = try XCTUnwrap(JanisNotes.path(restored.url))
        let reopened = JanisNoteView(store: vault, path: restoredPath, tabId: restored.id, drafts: defaults) { _ in }
        for _ in 0..<100 where noteEditor(reopened) == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(noteEditor(reopened)?.string, "unsaved draft")
        XCTAssertEqual(try vault.read("Renamed.md").text, "base")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    @MainActor
    private func noteEditor(_ view: NSView) -> NSTextView? {
        if let scroll = view as? NSScrollView, let editor = scroll.documentView as? NSTextView, editor.isEditable {
            return editor
        }
        for child in view.subviews {
            if let editor = noteEditor(child) { return editor }
        }
        return nil
    }

    func testMissingNoteCanBeRecoveredWithoutRecreatingOriginal() throws {
        try withVault { vault in
            let recovered = try vault.recover("draft", from: "Missing/Note.md")
            XCTAssertEqual(try vault.read(recovered).text, "draft")
            XCTAssertThrowsError(try vault.read("Missing/Note.md"))
        }
    }

    func testConcurrentReplacementPreservesDisplacedBytes() throws {
        try withVault { vault in
            let file = vault.root.appendingPathComponent("Note.md")
            try Data("base".utf8).write(to: file)
            let base = try vault.read("Note.md")
            XCTAssertThrowsError(try vault.save("draft", path: "Note.md", base: base) {
                try Data("external".utf8).write(to: file, options: .atomic)
            }) { XCTAssertEqual($0 as? JanisNotes.Failure, .conflict) }
            let entries = try FileManager.default.contentsOfDirectory(at: vault.root, includingPropertiesForKeys: nil)
            XCTAssertTrue(try entries.map { try String(contentsOf: $0, encoding: .utf8) }.contains("external"))
        }
    }

    func testReplacementDoesNotFollowSwappedParent() throws {
        try withVault { vault in
            let parent = vault.root.appendingPathComponent("Folder")
            let moved = vault.root.appendingPathComponent("Moved")
            let outside = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: outside) }
            for directory in [parent, outside] {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                try Data("base".utf8).write(to: directory.appendingPathComponent("Note.md"))
            }
            let base = try vault.read("Folder/Note.md")
            _ = try vault.save("draft", path: "Folder/Note.md", base: base) {
                try FileManager.default.moveItem(at: parent, to: moved)
                try FileManager.default.createSymbolicLink(at: parent, withDestinationURL: outside)
            }
            XCTAssertThrowsError(try vault.read("Folder/Note.md"))
            XCTAssertEqual(try String(contentsOf: outside.appendingPathComponent("Note.md"), encoding: .utf8), "base")
        }
    }

    func testHiddenPathsAndFencedLinksAreExcluded() throws {
        try withVault { vault in
            let hidden = vault.root.appendingPathComponent(".obsidian")
            try FileManager.default.createDirectory(at: hidden, withIntermediateDirectories: false)
            try Data("secret".utf8).write(to: hidden.appendingPathComponent("Hidden.md"))
            try Data("visible".utf8).write(to: vault.root.appendingPathComponent("Café.md"))
            XCTAssertThrowsError(try vault.read(".obsidian/Hidden.md"))
            XCTAssertEqual(vault.search("secret"), [])
            XCTAssertNil(vault.resolveLink(".obsidian/Hidden", from: "Index.md"))
            let link = "CAFE\u{301}#Heading|Alias"
            XCTAssertNotNil(vault.resolveLink(link, from: "Index.md"))
            let text = "[[Café]]\n```swift\n[[Code]]\n```\n    [[Indented]]"
            XCTAssertEqual(JanisNoteView.previewLinks(text).map { $0.1 }, ["Café"])
        }
    }

    func testSavePreservesByteStyleAndMetadata() throws {
        try withVault { vault in
            let file = vault.root.appendingPathComponent("Note.md")
            try Data([0xEF, 0xBB, 0xBF] + Array("one\r\ntwo\r\n".utf8)).write(to: file)
            let manager = FileManager.default
            try manager.setAttributes([.posixPermissions: 0o640,
                                       .creationDate: Date(timeIntervalSince1970: 1_600_000_000)], ofItemAtPath: file.path)
            let marker = Data("fixture".utf8)
            XCTAssertEqual(marker.withUnsafeBytes { bytes in
                unsafe setxattr(file.path, "user.lilo.fixture", bytes.baseAddress, bytes.count, 0, 0)
            }, 0)
            let base = try vault.read("Note.md")
            _ = try vault.save("new\nline\n", path: "Note.md", base: base)
            XCTAssertEqual(try Data(contentsOf: file), Data([0xEF, 0xBB, 0xBF] + Array("new\r\nline\r\n".utf8)))
            let attrs = try manager.attributesOfItem(atPath: file.path)
            XCTAssertEqual(attrs[.posixPermissions] as? Int, 0o640)
            XCTAssertEqual(attrs[.creationDate] as? Date, Date(timeIntervalSince1970: 1_600_000_000))
            XCTAssertEqual(unsafe getxattr(file.path, "user.lilo.fixture", nil, 0, 0, 0), marker.count)
        }
    }

    func testOversizedMarkdownIsRejected() throws {
        try withVault { vault in
            try Data(repeating: 65, count: 2 * 1024 * 1024 + 1).write(to: vault.root.appendingPathComponent("Large.md"))
            XCTAssertThrowsError(try vault.read("Large.md")) { XCTAssertEqual($0 as? JanisNotes.Failure, .tooLarge) }
        }
    }

    func testRejectsTraversalAndEscapingSymlink() throws {
        try withVault { vault in
            XCTAssertThrowsError(try vault.file("../Outside.md"))
            try FileManager.default.createSymbolicLink(at: vault.root.appendingPathComponent("Escape"),
                                                       withDestinationURL: vault.root.deletingLastPathComponent())
            XCTAssertThrowsError(try vault.file("Escape/Outside.md"))
        }
    }
}
