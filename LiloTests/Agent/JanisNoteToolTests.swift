import Foundation
import XCTest
@testable import Lilo

final class JanisNoteToolTests: XCTestCase {
    func testCreateAppendAndRetryPreserveExistingMarkdown() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let notes = JanisNotes(root: root, journal: root.deletingLastPathComponent().appendingPathComponent(root.lastPathComponent + "-journal"))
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
        XCTAssertEqual(result.text, "original\n\naddition\n")
        let journal = root.deletingLastPathComponent().appendingPathComponent(root.lastPathComponent + "-journal")
        defer { try? FileManager.default.removeItem(at: journal) }
        let namespace = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: journal, includingPropertiesForKeys: nil).first)
        let record = namespace.appendingPathComponent(append.uuidString + ".json")
        var pending = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: record)) as? [String: Any])
        pending["committed"] = false
        try JSONSerialization.data(withJSONObject: pending).write(to: record)
        try notes.apply(.append, path: path, text: "addition", operationId: append, base: result)
        XCTAssertEqual(try notes.read(path), result)
        XCTAssertEqual(result.text.components(separatedBy: "addition").count, 2)
        XCTAssertEqual(notes.search("addition"), [path])
    }

    func testAppendRetainsExistingBOMAndCRLFBytes() throws {
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let vault = fixture.appendingPathComponent("Vault")
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let notes = JanisNotes(root: vault, journal: fixture.appendingPathComponent("Journal"))
        let path = "Notes.md"
        let file = vault.appendingPathComponent(path)
        let bom: [UInt8] = [0xEF, 0xBB, 0xBF]
        try Data(bom + Array("one\r\ntwo".utf8)).write(to: file)
        try notes.apply(.append, path: path, text: "three\nfour", operationId: UUID(), base: notes.read(path))
        XCTAssertEqual(try Data(contentsOf: file), Data(bom + Array("one\r\ntwo\r\nthree\r\nfour\r\n".utf8)))
    }

    @MainActor
    func testNoteWriteIsConsequentialAndPersonalReadsRequireConsent() throws {
        XCTAssertEqual(try JanisAgentPolicy.level("note_write", [:]), .consequential)
        XCTAssertTrue(JanisAgentPolicy.requiresConsent(try JanisAgentPolicy.level("note_read", [:]), profile: .personal))
    }
}

@MainActor
final class JanisNoteSearchToolTests: AgentToolTestCase {
    func testNotesSearchMarksOnlyTruncatedResults() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let vault = root.appendingPathComponent("Vault")
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let notes = JanisNotes(root: vault, journal: root.appendingPathComponent("Journal"))
        control.janisNotesOverride = notes
        for index in 1...21 {
            try Data("Astronomy".utf8).write(to: vault.appendingPathComponent("Note-\(index).md"))
        }

        let cases: [(limit: Int?, count: Int, truncated: Bool)] = [(nil, 20, true), (21, 21, false), (22, 21, false)]
        for testCase in cases {
            var arguments: [String: Any] = ["query": "astronomy"]
            if let limit = testCase.limit { arguments["limit"] = limit }
            let reply = await client.callTool("notes_search", arguments)
            XCTAssertFalse(reply.isError, reply.text)
            let result = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(reply.text.utf8)) as? [String: Any])
            let paths = try XCTUnwrap(result["paths"] as? [String])
            XCTAssertEqual(paths.count, testCase.count)
            XCTAssertEqual(paths, notes.search("astronomy", limit: testCase.limit ?? 20))
            if testCase.truncated {
                XCTAssertEqual(result["truncated"] as? Bool, true)
                XCTAssertTrue((result["message"] as? String)?.contains("first 20 matches") == true)
            } else {
                XCTAssertEqual(Set(result.keys), ["paths"])
            }
        }
    }
}

@MainActor
final class JanisNoteConsentTests: AgentToolTestCase {
    func testWriteDenialAndVersionChangeLeaveTheFileUntouched() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let vault = root.appendingPathComponent("Vault")
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let notes = JanisNotes(root: vault, journal: root.appendingPathComponent("Journal"))
        control.janisNotesOverride = notes
        let file = vault.appendingPathComponent("Note.md")
        try Data("base".utf8).write(to: file)
        let arguments = ["path": "Note.md", "mode": "append", "text": "addition", "operationId": UUID().uuidString]

        let denied = Task { (await client.callTool("note_write", arguments)).meta["lilo/errorCode"] as? String }
        let prompted = await pollUntil { !self.control.pendingConsentAnswers.isEmpty }
        XCTAssertTrue(prompted)
        control.answerConsent(try XCTUnwrap(control.pendingConsentAnswers.keys.first), granted: false)
        let denial = await denied.value
        XCTAssertEqual(denial, "needs_user")
        XCTAssertEqual(try notes.read("Note.md").text, "base")

        let changed = Task { (await client.callTool("note_write", arguments)).meta["lilo/errorCode"] as? String }
        let askedAgain = await pollUntil { !self.control.pendingConsentAnswers.isEmpty }
        XCTAssertTrue(askedAgain)
        try Data("external".utf8).write(to: file, options: .atomic)
        control.answerConsent(try XCTUnwrap(control.pendingConsentAnswers.keys.first), granted: true)
        let conflict = await changed.value
        XCTAssertEqual(conflict, "conflict")
        XCTAssertEqual(try notes.read("Note.md").text, "external")

        let allowed = Task {
            let reply = await client.callTool("note_write", arguments)
            return (reply.isError, reply.text)
        }
        let askedToCommit = await pollUntil { !self.control.pendingConsentAnswers.isEmpty }
        XCTAssertTrue(askedToCommit)
        control.answerConsent(try XCTUnwrap(control.pendingConsentAnswers.keys.first), granted: true)
        let success = await allowed.value
        XCTAssertFalse(success.0, success.1)
        XCTAssertTrue(try notes.read("Note.md").text.hasPrefix("external\naddition"))
    }
}
