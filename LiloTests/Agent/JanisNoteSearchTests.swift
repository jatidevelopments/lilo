import Foundation
import XCTest
@testable import Lilo

final class JanisNoteSearchTests: XCTestCase {
    func testCommandBarReturnsAnOpenableNoteForBodyMatch() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("Markdown mentions astronomy.".utf8).write(to: root.appendingPathComponent("Journal.md"))
        let notes = JanisNotes(root: root)
        XCTAssertEqual(SearchBridgeHandler.noteRows("astronomy", notes: notes),
                       [["id": "Journal.md", "title": "Journal", "snippet": "Journal.md"]])
        XCTAssertTrue(SearchBridgeHandler.noteRows("missing", notes: notes).isEmpty)
    }
}
