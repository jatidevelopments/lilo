import Foundation
import XCTest
import WebKit
@testable import Lilo

final class ReportsDocumentTests: XCTestCase {
    func testMissingOriginalUsesNewestAvailableSnapshot() throws {
        try ReportsFixture.withIndex { index, path in
            try index.access(writing: true) { db in
                try ReportsIndex.run(db, "INSERT INTO versions VALUES(?, 'ab1234', 1, 'Report', 1), (?, 'ab9999', 2, 'Report', 1)",
                                     [.text(path), .text(path)])
            }
            let folder = index.url.deletingLastPathComponent().appendingPathComponent("versions/ab")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent("ab1234.pdf")
            try Data().write(to: file)
            let document = try index.document(path: path)
            XCTAssertTrue(document.snapshot)
            XCTAssertEqual(document.file, file)
            XCTAssertEqual(document.version.hash, "ab1234")
            try FileManager.default.removeItem(at: file)
            XCTAssertThrowsError(try index.document(path: path)) {
                XCTAssertEqual($0 as? ReportsIndex.Failure, .notFound)
            }
        }
    }

    func testOpenFamilyWithOnlyHistoricalPath() throws {
        try ReportsFixture.withIndex { index, path in
            let historical = URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("report-v2.pdf").path
            try index.access(writing: true) { db in
                try ReportsIndex.run(db, "DELETE FROM docs")
                try ReportsIndex.run(db, "INSERT INTO versions VALUES(?, 'ab1234', 1, 'Report', 1)", [.text(historical)])
            }
            let file = try XCTUnwrap(index.snapshotURL("ab1234"))
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: file)
            let document = try index.resolveDocument(id: ReportsIndex.reportID(path: path))
            XCTAssertEqual(document.reference.path, historical)
            XCTAssertEqual(document.file, file)
            XCTAssertTrue(document.snapshot)
        }
    }

    func testStoredVersionAndWritesRejectChangedFileBeforeReindex() throws {
        try ReportsFixture.withIndex { index, path in
            let file = URL(fileURLWithPath: path)
            let hash = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
            try Data().write(to: file)
            try index.access(writing: true) { db in
                try ReportsIndex.run(db, "UPDATE docs SET hash=?", [.text(hash)])
            }
            let document = try index.document(path: path)
            try Data("changed".utf8).write(to: file)
            XCTAssertThrowsError(try index.document(path: path, reference: document.reference)) {
                XCTAssertEqual($0 as? ReportsIndex.Failure, .conflict)
            }
            XCTAssertThrowsError(try index.mark(.done, path: path, reference: document.reference)) {
                XCTAssertEqual($0 as? ReportsIndex.Failure, .conflict)
            }
            XCTAssertEqual(try index.access { db in
                try ReportsIndex.rows(db, "SELECT count(*) FROM state") { $0.integer(0) }.first
            }, 0)
        }
    }

    func testDocumentAndSearchUseEarliestDateForIdenticalContent() throws {
        try ReportsFixture.withIndex { index, path in
            try Data().write(to: URL(fileURLWithPath: path))
            try index.access(writing: true) { db in
                try ReportsIndex.run(db, "UPDATE docs SET mtime=10")
                try ReportsIndex.run(db, "INSERT INTO versions VALUES(?, 'ab1234', 1, 'Report', 1)", [.text(path)])
                try ReportsIndex.run(db, "INSERT INTO state VALUES(?, NULL, 5)", [.text(path)])
                try ReportsIndex.run(db, "INSERT INTO fts VALUES(?,'Report','forecast')", [.text(path)])
            }
            let hit = try XCTUnwrap(index.search("forecast").first)
            let document = try index.resolveDocument(id: hit.family.id)
            XCTAssertEqual(document.version.date, 1)
            XCTAssertEqual(document.version.date, hit.family.date)
            XCTAssertEqual(document.status, "done")
            XCTAssertEqual(document.status, hit.family.status)
        }
    }

    @MainActor
    func testMissingHTMLResourcesAreCountedOnceAndStayWithinRoot() throws {
        try ReportsFixture.withIndex { index, _ in
            let root = index.url.deletingLastPathComponent().appendingPathComponent("report")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            let page = root.appendingPathComponent("index.html")
            try Data(#"<link rel="stylesheet" href="style.css"><img src="image.png">"#.utf8).write(to: page)
            try Data().write(to: root.appendingPathComponent("image.png"))
            try Data("private".utf8).write(to: root.appendingPathComponent("secret.txt"))
            let css = root.appendingPathComponent("style.css")
            try Data().write(to: css)
            try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("outside"), withDestinationURL: index.url)
            let resources = ReportsResources(page: page)
            @MainActor func resolve(_ path: String) throws -> URL? {
                resources.resolve(try XCTUnwrap(URL(string: "report-resource://local/" + path)))
            }
            XCTAssertEqual(try resolve("style.css")?.resolvingSymlinksInPath(), css.resolvingSymlinksInPath())
            XCTAssertNotNil(try resolve("image.png"))
            XCTAssertNil(try resolve("secret.txt"))
            XCTAssertNil(try resolve("missing.png"))
            XCTAssertNil(try resolve("missing.png"))
            XCTAssertEqual(resources.missing.count, 2)
            XCTAssertNil(try resolve("outside"))
            XCTAssertEqual(resources.missing.count, 3)
            XCTAssertFalse(WKEngineFactory.reportConfiguration(handler: resources).websiteDataStore.isPersistent)
        }
    }

    @MainActor
    func testWebKitLoadsReferencedImageAndRejectsUnreferencedFetch() async throws {
        let (_, path, home) = try ReportsFixture.makeIndex()
        defer { try? FileManager.default.removeItem(at: home) }
        let root = URL(fileURLWithPath: path).deletingLastPathComponent()
        let page = root.appendingPathComponent("index.html")
        let html = """
            <img id="image" src="image.png">
            <script>
            window.secret = "pending";
            fetch("secret.txt").then(r => r.text()).then(s => window.secret = s,
                                                        () => window.secret = "blocked");
            </script>
            """
        try Data(html.utf8).write(to: page)
        try Data("private".utf8).write(to: root.appendingPathComponent("secret.txt"))
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC"))
        try png.write(to: root.appendingPathComponent("image.png"))
        let resources = ReportsResources(page: page)
        let web = WKWebView(frame: .zero, configuration: WKEngineFactory.reportConfiguration(handler: resources))
        web.navigationDelegate = resources
        web.load(URLRequest(url: try XCTUnwrap(URL(string: "report-resource://local/index.html"))))
        let deadline = ContinuousClock.now + .seconds(5)
        var observed: String?
        repeat {
            observed = try await web.evaluateJavaScript(
                "document.getElementById('image')?.naturalWidth + ':' + window.secret"
            ) as? String
            if observed == "1:blocked" { break }
            try await Task.sleep(for: .milliseconds(50))
        } while ContinuousClock.now < deadline
        XCTAssertEqual(observed, "1:blocked")
    }

    @MainActor
    func testExistingUnreadableResourceIsCountedOnce() throws {
        try ReportsFixture.withIndex { index, _ in
            let root = index.url.deletingLastPathComponent()
            let page = root.appendingPathComponent("index.html")
            let image = root.appendingPathComponent("image.png")
            try Data(#"<img src="image.png">"#.utf8).write(to: page)
            try Data().write(to: image)
            let resources = ReportsResources(page: page) { file in
                if file.lastPathComponent == "image.png" { throw CocoaError(.fileReadNoPermission) }
                return try Data(contentsOf: file)
            }
            let url = try XCTUnwrap(URL(string: "report-resource://local/image.png"))
            XCTAssertNotNil(resources.resolve(url))
            XCTAssertNil(resources.read(url))
            XCTAssertNil(resources.read(url))
            XCTAssertEqual(resources.missing.count, 1)
        }
    }

    @MainActor
    func testOpenMarkCommentAndRestoreFromStoredTab() throws {
        try ReportsFixture.withIndex { index, path in
            try Data().write(to: URL(fileURLWithPath: path))
            let report = try index.document(path: path)
            let tab = Tab(url: report.reference.url, title: report.version.title, kind: .document)
            let persisted = try JSONEncoder().encode(StoredTab(tab))
            let restored = try JSONDecoder().decode(StoredTab.self, from: persisted)
            let restoredTab = Tab(restored, spaceId: UUID(), groupId: nil)
            XCTAssertEqual(restoredTab.kind, .document)
            XCTAssertEqual(ReportsDocument.Reference(url: restoredTab.url), report.reference)
            try index.mark(.done, path: path)
            try index.comment(path: path, body: "Reviewed", operation: -456)
            let updated = try index.document(path: path, reference: report.reference)
            XCTAssertEqual(updated.status, "done")
            XCTAssertEqual(updated.comments, ["Reviewed"])
            try index.access { db in
                let state = try ReportsIndex.rows(db, "SELECT done FROM state WHERE path=? AND done>=1", [.text(path)]) { _ in true }
                let rows = try ReportsIndex.rows(db, "SELECT substr(body,1,length(body)) FROM comments WHERE path=?", [.text(path)]) { ReportsIndex.string($0, 0) }
                XCTAssertEqual(state, [true])
                XCTAssertEqual(rows, ["Reviewed"])
            }
        }
    }
}
