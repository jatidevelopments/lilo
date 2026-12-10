import Foundation
import XCTest
@testable import Lilo

enum ReportsFixture {
    static func withIndex(_ body: (ReportsIndex, String) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = ReportsIndex(url: directory.appendingPathComponent("index.sqlite"), timeout: 15)
        try Data().write(to: index.url)
        try index.access(writing: true) { db in
            try ReportsIndex.run(db, "CREATE TABLE docs(path TEXT PRIMARY KEY, mtime REAL, title TEXT, pages INTEGER, shown INTEGER, hash TEXT)")
            try ReportsIndex.run(db, "CREATE TABLE versions(path TEXT, hash TEXT, mtime REAL, title TEXT, pages INTEGER)")
            try ReportsIndex.run(db, "CREATE TABLE state(path TEXT PRIMARY KEY, opened REAL, done REAL)")
            try ReportsIndex.run(db, "CREATE TABLE comments(id INTEGER PRIMARY KEY, path TEXT, page INTEGER, body TEXT, created REAL)")
            try ReportsIndex.run(db, "CREATE TABLE shares(family TEXT PRIMARY KEY, id TEXT, key TEXT, hash TEXT, revoked INTEGER, mode TEXT)")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = [index.url.path, "PRAGMA journal_mode=WAL"]
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let path = directory.appendingPathComponent("report.pdf").path
        try index.access(writing: true) { db in
            try ReportsIndex.run(db, "INSERT INTO docs VALUES(?,1,'Report',1,1,'ab1234')", [.text(path)])
        }
        try body(index, path)
    }
}

final class ReportsIndexTests: XCTestCase {
    func testLockedWriterAndIdempotentRetry() throws {
        try ReportsFixture.withIndex { index, path in
            try index.access(writing: true) { db in
                try ReportsIndex.run(db, "INSERT INTO comments VALUES(1,?,1,'existing',1)", [.text(path)])
                XCTAssertThrowsError(try index.comment(path: path, body: "new", operation: -7)) {
                    XCTAssertEqual($0 as? ReportsIndex.Failure, .busy)
                }
            }
            try index.comment(path: path, body: "new", operation: -7)
            try index.comment(path: path, body: "new", operation: -7)
            XCTAssertThrowsError(try index.comment(path: path, body: "different", operation: -7)) {
                XCTAssertEqual($0 as? ReportsIndex.Failure, .conflict)
            }
            let rows = try index.access { db in
                try ReportsIndex.rows(db, "SELECT body FROM comments ORDER BY id") { ReportsIndex.string($0, 0) }
            }
            XCTAssertEqual(rows, ["new", "existing"])
        }
    }
}
