import Foundation
import SQLite3
import XCTest
@testable import Lilo

enum ReportsFixture {
    static func withIndex(_ body: (ReportsIndex, String) throws -> Void) throws {
        let (index, path, home) = try makeIndex()
        defer { try? FileManager.default.removeItem(at: home) }
        try body(index, path)
    }

    static func makeIndex() throws -> (ReportsIndex, String, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let support = directory.appendingPathComponent("Library/Application Support/Reports")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let index = ReportsIndex(url: support.appendingPathComponent("index.sqlite"), timeout: 15)
        try Data().write(to: index.url)
        try index.access(writing: true) { db in
            try ReportsIndex.run(db, "CREATE TABLE docs(path TEXT PRIMARY KEY, mtime REAL, title TEXT, pages INTEGER, shown INTEGER, hash TEXT)")
            try ReportsIndex.run(db, "CREATE TABLE versions(path TEXT, hash TEXT, mtime REAL, title TEXT, pages INTEGER, PRIMARY KEY(path, hash))")
            try ReportsIndex.run(db, """
                CREATE VIRTUAL TABLE fts USING fts5(path UNINDEXED, title, body, tokenize='unicode61 remove_diacritics 2')
                """)
            try ReportsIndex.run(db, "CREATE TABLE state(path TEXT PRIMARY KEY, opened REAL, done REAL)")
            try ReportsIndex.run(db, "CREATE TABLE comments(id INTEGER PRIMARY KEY, path TEXT, page INTEGER, body TEXT, created REAL)")
            try ReportsIndex.run(db, "CREATE TABLE shares(family TEXT PRIMARY KEY, id TEXT, key TEXT, hash TEXT, revoked INTEGER DEFAULT 0, updated REAL, mode TEXT DEFAULT 'pdf')")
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
        return (index, path, directory)
    }
}

final class ReportsIndexTests: XCTestCase {
    func testCLIAndLiloReadEachOthersWrites() throws {
        try ReportsFixture.withIndex { index, path in
            try Data().write(to: URL(fileURLWithPath: path))
            let id = ReportsIndex.reportID(path: path)
            // reports.py cmd_read / cmd_comment (SQLite assigns the comment ID).
            try index.access(writing: true) { db in
                try ReportsIndex.run(db, """
                    INSERT INTO state(path, opened) VALUES(?,?)
                    ON CONFLICT(path) DO UPDATE SET opened=excluded.opened
                    """, [.text(path), .number(2)])
                try ReportsIndex.run(db, "INSERT INTO comments(path,page,body,created) VALUES(?,?,?,?)",
                                     [.text(path), .integer(2), .text("From CLI"), .number(2)])
            }
            let read = try index.resolveDocument(id: id)
            XCTAssertEqual(read.status, "read")
            XCTAssertEqual(read.comments, ["From CLI"])

            let entry = try index.family(id: id).current
            try index.mark(.done, path: path, now: Date(timeIntervalSince1970: 3), approved: entry)
            try index.comment(path: path, page: 3, body: "From Lilo", operation: -456, approved: entry)
            try index.comment(path: path, page: 3, body: "From Lilo", operation: -456, approved: entry)

            try index.access { db in
                // The CLI's family state query and comments_of query.
                let states = try ReportsIndex.rows(db, "SELECT path, opened, done FROM state") { row in
                    [ReportsIndex.string(row, 0), String(row.double(1)), String(row.double(2))]
                }
                XCTAssertEqual(states, [[path, "2.0", "3.0"]])
                let comments = try ReportsIndex.rows(db, """
                    SELECT id,page,substr(body,1,length(body)),created,path FROM comments WHERE path IN (?) ORDER BY created
                    """, [.text(path)]) { row in
                    [String(row.integer(0)), String(row.integer(1)),
                     ReportsIndex.string(row, 2), ReportsIndex.string(row, 4)]
                }
                XCTAssertEqual(comments, [["1", "2", "From CLI", path], ["2", "3", "From Lilo", path]])
            }

            try index.access(writing: true) { db in
                try ReportsIndex.run(db, "UPDATE state SET done=NULL WHERE path=?", [.text(path)])
                try ReportsIndex.run(db, "UPDATE docs SET hash='cd5678',mtime=4 WHERE path=?", [.text(path)])
            }
            XCTAssertNotEqual(try index.resolveDocument(id: id).status, "done")
            XCTAssertThrowsError(try index.mark(.done, path: path, approved: entry)) {
                XCTAssertEqual($0 as? ReportsIndex.Failure, .conflict)
            }
        }
    }

    func testAutomaticRowIDsWhenLiloWritesFirst() throws {
        try ReportsFixture.withIndex { index, path in
            try index.comment(path: path, body: "Lilo", operation: -7)
            try index.access(writing: true) { db in
                try ReportsIndex.run(db, "INSERT INTO comments(path,page,body,created) VALUES(?,1,'CLI',2)", [.text(path)])
            }
            let ids = try index.access { db in
                try ReportsIndex.rows(db, "SELECT id FROM comments ORDER BY id") { $0.integer(0) }
            }
            XCTAssertEqual(ids, [1, 2])
        }
    }

    func testRealCLICompetesForLiloWriteTransaction() throws {
        let (index, path, home) = try ReportsFixture.makeIndex()
        defer { try? FileManager.default.removeItem(at: home) }
        let cli = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("projects/Reports/cli/reports.py")
        try XCTSkipUnless(FileManager.default.isReadableFile(atPath: cli.path))
        func runCLI() throws -> (Int32, String) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.environment = ProcessInfo.processInfo.environment.merging(["HOME": home.path]) { _, fixture in fixture }
            process.arguments = ["python3", cli.path, "comment", path, "CLI", "--operation-id", "-8"]
            let output = Pipe()
            process.standardOutput = output
            process.standardError = output
            try process.run()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        }
        try index.access(writing: true) { _ in
            let (code, response) = try runCLI()
            XCTAssertNotEqual(code, 0)
            XCTAssertTrue(response.contains("busy:"), response)
        }
        try index.comment(path: path, body: "Lilo", operation: -7)
        let (code, response) = try runCLI()
        XCTAssertEqual(code, 0, response)
        let ids = try index.access { db in
            try ReportsIndex.rows(db, "SELECT id FROM comments ORDER BY id") { $0.integer(0) }
        }
        XCTAssertEqual(ids, [1, 2])
    }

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
                try ReportsIndex.rows(db, "SELECT substr(body,1,length(body)) FROM comments ORDER BY id") { ReportsIndex.string($0, 0) }
            }
            XCTAssertEqual(rows, ["existing", "new"])
        }
    }
}

final class ReportsSearchTests: XCTestCase {
    func testSearchOpensCheckpointedWALIndexWithoutSidecars() throws {
        try ReportsFixture.withIndex { index, path in
            try index.access(writing: true) { db in
                try ReportsIndex.run(db, "INSERT INTO fts VALUES(?,'Report','Indexed forecast')", [.text(path)])
            }
            let copy = index.url.deletingLastPathComponent().appendingPathComponent("checkpointed.sqlite")
            let checkpoint = Process()
            checkpoint.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
            checkpoint.arguments = [index.url.path, "PRAGMA wal_checkpoint(TRUNCATE)"]
            checkpoint.standardOutput = FileHandle.nullDevice
            try checkpoint.run()
            checkpoint.waitUntilExit()
            XCTAssertEqual(checkpoint.terminationStatus, 0)
            try FileManager.default.copyItem(at: index.url, to: copy)

            let hits = try ReportsIndex(url: copy).search("forecast")
            XCTAssertEqual(hits.map(\.family.current.path), [path])
        }
    }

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
