import Foundation
import XCTest
@testable import Lilo

final class JanisNoteToolTests: XCTestCase {
    func testCreateAppendAndRetryPreserveExistingMarkdown() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let notes = JanisNotes(root: root)
        let path = "Notes.md"
        let create = UUID()
        let append = UUID()
        try notes.apply(.create, path: path, text: "original", operationId: create, base: nil)
        let base = try notes.read(path)
        XCTAssertThrowsError(try notes.apply(.create, path: path, text: "overwrite", operationId: UUID(), base: base))
        try notes.apply(.append, path: path, text: "addition", operationId: append, base: base)
        let result = try notes.read(path)
        try notes.apply(.append, path: path, text: "addition", operationId: append, base: result)
        XCTAssertThrowsError(try notes.apply(.append, path: path, text: "different", operationId: append, base: result))
        XCTAssertEqual(try notes.read(path), result)
        XCTAssertTrue(result.text.hasPrefix("original"))
        XCTAssertEqual(result.text.components(separatedBy: "addition").count, 2)
        XCTAssertEqual(notes.search("addition"), [path])
    }

    @MainActor
    func testNoteWriteIsConsequentialAndPersonalReadsRequireConsent() throws {
        XCTAssertEqual(try JanisAgentPolicy.level("note_write", [:]), .consequential)
        XCTAssertTrue(JanisAgentPolicy.requiresConsent(try JanisAgentPolicy.level("note_read", [:]), profile: .personal))
    }
}
