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
            try ReportsIndex.run(db, """
                CREATE VIRTUAL TABLE fts USING fts5(path UNINDEXED, title, body, tokenize='unicode61 remove_diacritics 2')
                """)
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

final class ReportsSearchTests: XCTestCase {
    func testTitleAndIndexedHTMLTextOpenDocument() throws {
        try ReportsFixture.withIndex { index, pdf in
            let html = index.url.deletingLastPathComponent().appendingPathComponent("web/metrics.html")
            try FileManager.default.createDirectory(at: html.deletingLastPathComponent(), withIntermediateDirectories: false)
            try Data("<p>On disk only</p>".utf8).write(to: html)
            try index.access(writing: true) { db in
                try ReportsIndex.run(db, "INSERT INTO docs VALUES(?,2,'Metrics',0,1,'cd5678')", [.text(html.path)])
                try ReportsIndex.run(db, "INSERT INTO fts VALUES(?,'Metrics','Indexed forecast')", [.text(html.path)])
                try ReportsIndex.run(db, "INSERT INTO fts VALUES(?,'Report','')", [.text(pdf)])
            }
            let title = try XCTUnwrap(index.search("metri").first)
            XCTAssertEqual(try index.search("fore").first?.family.id, title.family.id)
            XCTAssertEqual(try index.search("fore").first?.snippet, "Indexed «forecast»")
            XCTAssertTrue(try index.search("disk").isEmpty)
            let report = try index.resolveDocument(id: title.family.id)
            XCTAssertEqual(report.file, html)
            XCTAssertEqual(ReportsDocument.Reference(url: report.reference.url), report.reference)
        }
    }

    func testCLISearchRankingAndMetadata() throws {
        try ReportsFixture.withIndex { index, original in
            let root = index.url.deletingLastPathComponent()
            let other = root.appendingPathComponent("Second.pdf").path
            let alias = root.appendingPathComponent("Second copy.pdf").path
            let orphan = root.appendingPathComponent("Deleted.pdf").path
            try index.access(writing: true) { db in
                for path in [other, alias] {
                    try ReportsIndex.run(db, "INSERT INTO docs VALUES(?,2,'Canonical title',4,1,'cd5678')", [.text(path)])
                }
                try ReportsIndex.run(db, "INSERT INTO state VALUES(?,3,NULL)", [.text(alias)])
                try ReportsIndex.run(db, "INSERT INTO comments VALUES(1,?,1,'Existing',3)", [.text(alias)])
                try ReportsIndex.run(db, "INSERT INTO fts VALUES(?,'','forecast forecast forecast')", [.text(orphan)])
                try ReportsIndex.run(db, "INSERT INTO fts VALUES(?,'','forecast forecast')", [.text(alias)])
                try ReportsIndex.run(db, "INSERT INTO fts VALUES(?,'','forecast forecast')", [.text(other)])
                try ReportsIndex.run(db, "INSERT INTO fts VALUES(?,'','short forecast with several surrounding words')", [.text(original)])
            }
            // reports.py cmd_search first selects ranked FTS paths, then skips missing families and repeated IDs.
            let expected = try index.access { db in
                try ReportsIndex.rows(db, """
                    SELECT path, snippet(fts, -1, '«', '»', '…', 14)
                    FROM fts WHERE fts MATCH ? ORDER BY rank LIMIT 300
                    """, [.text("\"fore\"*")]) { (ReportsIndex.string($0, 0), ReportsIndex.string($0, 1)) }
            }
            let secondFamilySnippet = try XCTUnwrap(expected.first { $0.0 == other || $0.0 == alias }?.1)
            let hits = try index.search("fore", baseline: 0)
            XCTAssertEqual(hits.map(\.family.id), ["Weitere||second", ReportsIndex.reportID(path: original)])
            XCTAssertEqual(hits.map(\.family.current.path), [other, original])
            XCTAssertEqual(hits.first?.snippet, secondFamilySnippet)
            XCTAssertEqual(try index.search("fore", limit: 1, baseline: 0).count, 1)
            let row = try XCTUnwrap(hits.first?.json)
            XCTAssertEqual(row["title"] as? String, "Canonical title")
            XCTAssertEqual(row["project"] as? String, "Weitere")
            XCTAssertTrue(row["subproject"] is NSNull)
            XCTAssertEqual(row["status"] as? String, "read")
            XCTAssertEqual(row["pages"] as? Int, 4)
            XCTAssertEqual(row["versions"] as? Int, 1)
            XCTAssertEqual(row["comments"] as? Int, 1)
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "dd.MM.yyyy HH:mm"
            XCTAssertEqual(row["date"] as? String, formatter.string(from: Date(timeIntervalSince1970: 2)))
        }
    }
}
