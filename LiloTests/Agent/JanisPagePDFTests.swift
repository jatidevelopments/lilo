import CryptoKit
import PDFKit
import WebKit
import XCTest
@testable import Lilo

@MainActor
final class JanisPagePDFTests: AgentToolTestCase {
    func testPagePDFPrintsMultipleA4Pages() async throws {
        let number = try await agentTab(showing: """
            <section style="page-break-after: always">First printed page</section>
            <section>Second printed page</section>
            """)
        // AppKit runs the print operation on the agent's real, attached page view.
        let engine = try engine(forTab: number)
        let tabId = engine.id
        window.switchToSpace(try XCTUnwrap(agentsSpaceId))
        window.activateTabStateFirst(id: tabId)
        XCTAssertNotNil(engine.wkWebView.window)
        let reply = await client.callTool("page_pdf", ["tabId": number])
        XCTAssertFalse(reply.isError, reply.text)
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(reply.text.utf8)) as? [String: String])
        let url = URL(fileURLWithPath: try XCTUnwrap(result["path"]))
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(url.deletingLastPathComponent().path, BuildIdentity.defaultDownloadsDirectory.appendingPathComponent("lilo").path)
        let pdf = try XCTUnwrap(PDFDocument(url: url))
        XCTAssertEqual(pdf.pageCount, 2)
        for index in 0..<pdf.pageCount {
            let page = try XCTUnwrap(pdf.page(at: index))
            let size = page.bounds(for: .mediaBox).size
            XCTAssertEqual(size.width, 595.28, accuracy: 1)
            XCTAssertEqual(size.height, 841.89, accuracy: 1)
        }
        XCTAssertTrue(pdf.string?.contains("Second printed page") == true)
    }

    func testPagePDFWaitReportsBusyWhenLoadDoesNotFinish() async throws {
        let resume = DispatchSemaphore(value: 0)
        let server = try await TinyHTTPServer { _ in
            _ = resume.wait(timeout: .now() + 5)
            return ("200 OK", ["Content-Type: text/html"], Data("<p>Finished</p>".utf8))
        }
        defer {
            resume.signal()
            withExtendedLifetime(server) {}
        }
        let number = try await newAgentTab()
        let engine = try engine(forTab: number)
        engine.loadURL(try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/")))
        let loading = await pollUntil { engine.wkWebView.isLoading }
        XCTAssertTrue(loading)
        do {
            try await AgentTools.waitForPDFPage(engine.wkWebView, timeout: .zero)
            XCTFail("Expected a busy error")
        } catch let error as AgentToolError {
            XCTAssertEqual(error.code, JanisToolCode.busy.rawValue)
            XCTAssertEqual(error.message, "Page is still loading")
        }
    }
}

@MainActor
final class JanisDownloadTests: AgentToolTestCase {
    func testDownloadReturnsSizeAndSHA256For50MB() async throws {
        let data = Data(repeating: 42, count: 50 * 1024 * 1024)
        let filename = "\(UUID()).bin"
        let server = try await TinyHTTPServer { _ in
            ("200 OK", ["Content-Type: application/octet-stream", "Content-Disposition: attachment; filename=\(filename)"], data)
        }
        let tab = try await newAgentTab()
        let reply = await client.callTool("download", ["tabId": tab, "url": "http://127.0.0.1:\(server.port)/\(filename)"])
        withExtendedLifetime(server) {}
        XCTAssertFalse(reply.isError, reply.text)
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(reply.text.utf8)) as? [String: Any])
        let path = try XCTUnwrap(result["path"] as? String)
        defer { try? FileManager.default.removeItem(atPath: path) }
        XCTAssertEqual(result["status"] as? String, "complete")
        XCTAssertGreaterThan(result["downloadId"] as? Int ?? 0, 0)
        XCTAssertEqual(result["size"] as? Int, data.count)
        XCTAssertEqual(result["sha256"] as? String, SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
    }

    func testDownloadF1RejectsHTML() async throws {
        let server = try await TinyHTTPServer { request in
            if request.hasPrefix("GET /file ") { return ("302 Found", ["Location: /login"], Data()) }
            return ("200 OK", ["Content-Type: text/html"], Data("<form>Sign in</form>".utf8))
        }
        let tab = try await newAgentTab()
        let reply = await client.callTool("download", ["tabId": tab, "url": "http://127.0.0.1:\(server.port)/file"])
        withExtendedLifetime(server) {}
        XCTAssertEqual(reply.meta["lilo/errorCode"] as? String, "needs_user")
        XCTAssertNotNil(reply.meta["lilo/nextStep"])
    }

    func testApprovedDownloadRejectsCrossOriginRedirect() async throws {
        let target = try await TinyHTTPServer { _ in
            ("200 OK", ["Content-Type": "application/octet-stream"], Data([1]))
        }
        let targetPort = target.port
        let source = try await TinyHTTPServer { _ in
            ("302 Found", ["Location": "http://127.0.0.1:\(targetPort)/file.bin"], Data())
        }
        defer {
            withExtendedLifetime(source) {}
            withExtendedLifetime(target) {}
        }
        let tab = try await newAgentTab()
        let engine = try engine(forTab: tab)
        let space = try XCTUnwrap(context.spaceManager?.space(with: agentsSpaceId))
        let store = try context.profileContexts.context(for: space.profileId).downloads
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(source.port)/file"))
        do {
            _ = try await context.downloadManager.agentDownload(URLRequest(url: url), in: engine.wkWebView,
                                                                store: store, approvedOrigin: url)
            XCTFail("Expected the approved origin to reject the redirect")
        } catch let error as AgentToolError {
            XCTAssertEqual(error.code, "needs_user")
            XCTAssertNotNil(error.nextStep)
        }
    }

    func testDownloadFilenameMustBeOnePathComponent() {
        let directory = FileManager.default.temporaryDirectory
        for invalid in ["", ".", "..", "../file", "nested/file", "nested\\file", "/file", "file/"] {
            XCTAssertFalse(WKBackend.agentFilenameIsValid(invalid, in: directory), invalid)
        }
        XCTAssertTrue(WKBackend.agentFilenameIsValid("notes.pdf", in: directory))
    }

    func testDownloadF2ReservesTheSameNameAcrossProfiles() async throws {
        let filename = "\(UUID()).zip"
        let server = try await TinyHTTPServer { _ in
            ("200 OK", ["Content-Type": "application/octet-stream", "Content-Disposition": "attachment; filename=\(filename)"], Data([1]))
        }
        defer { withExtendedLifetime(server) {} }
        let profiles = try XCTUnwrap(context.profileManager)
        let otherID = try profiles.createProfile(name: "Other download profile").id
        let first = try context.profileContexts.context(for: space.profileId).downloads
        let second = try context.profileContexts.context(for: otherID).downloads
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = profiles.dataStore(for: otherID).backingStore
        let view = WKWebView(frame: .zero, configuration: configuration)
        let manager = context.downloadManager
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/file"))
        let folder = BuildIdentity.defaultDownloadsDirectory
        let expected = folder.appendingPathComponent(filename)
        let alternate = folder.appendingPathComponent(expected.deletingPathExtension().lastPathComponent + "-2.zip")
        let releaseFirst = DispatchSemaphore(value: 0)
        let firstServer = try await TinyHTTPServer { _ in
            _ = releaseFirst.wait(timeout: .now() + 10)
            return ("200 OK", ["Content-Type": "application/octet-stream"], Data([1]))
        }
        let firstURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(firstServer.port)/file"))
        let firstId = try manager.startExtensionDownload(request: URLRequest(url: firstURL), suggestedFilename: filename, in: first)
        defer {
            releaseFirst.signal()
            withExtendedLifetime(firstServer) {}
            try? FileManager.default.removeItem(at: expected)
            try? FileManager.default.removeItem(at: alternate)
        }
        XCTAssertTrue(InFlightDownloads.destinationPaths.contains(expected.standardizedFileURL.resolvingSymlinksInPath().path))
        let item = try await manager.agentDownload(URLRequest(url: url), in: view, store: second)
        XCTAssertEqual(item.filename, alternate.lastPathComponent)
        await manager.cancel(id: firstId, in: first)
    }

    func testDownloadF3CancellationRemovesPartialFile() async throws {
        let filename = "\(UUID()).bin"
        let data = Data(repeating: 42, count: 50 * 1024 * 1024)
        let releaseBody = DispatchSemaphore(value: 0)
        let server = try await TinyHTTPServer(afterFirstChunk: { _ = releaseBody.wait(timeout: .now() + 10) }) { _ in
            ("200 OK", ["Content-Type: application/octet-stream", "Content-Disposition: attachment; filename=\(filename)"], data)
        }
        let tab = try await newAgentTab()
        let engine = try engine(forTab: tab)
        let target = try XCTUnwrap(context.spaceManager?.space(with: agentsSpaceId))
        let store = try context.profileContexts.context(for: target.profileId).downloads
        let manager = context.downloadManager
        var destination: String?
        let observer = manager.addObserver { item in
            guard item.filename == filename, item.state == .inProgress, let id = item.id, destination == nil,
                  let attributes = try? FileManager.default.attributesOfItem(atPath: item.destinationPath),
                  let size = attributes[.size] as? NSNumber, size.int64Value > 0 else { return }
            destination = item.destinationPath
            Task { await manager.cancel(id: id, in: store) }
        }
        defer {
            releaseBody.signal()
            manager.removeObserver(observer)
            if let destination { try? FileManager.default.removeItem(atPath: destination) }
        }
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/\(filename)"))
        do {
            _ = try await manager.agentDownload(URLRequest(url: url), in: engine.wkWebView, store: store)
            XCTFail("Expected cancellation")
        } catch let error as AgentToolError {
            XCTAssertEqual(error.code, "unclear_outcome")
        }
        withExtendedLifetime(server) {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(destination)))
    }

    func testDownloadF4MapsDiskFullToConflict() {
        XCTAssertEqual(WKBackend.agentFailure(CocoaError(.fileWriteOutOfSpace)).code, "conflict")
    }
}
