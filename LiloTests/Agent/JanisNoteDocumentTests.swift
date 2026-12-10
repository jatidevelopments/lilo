import Foundation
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

    func testRejectsTraversalAndEscapingSymlink() throws {
        try withVault { vault in
            XCTAssertThrowsError(try vault.file("../Outside.md"))
            try FileManager.default.createSymbolicLink(at: vault.root.appendingPathComponent("Escape"),
                                                       withDestinationURL: vault.root.deletingLastPathComponent())
            XCTAssertThrowsError(try vault.file("Escape/Outside.md"))
        }
    }
}
