import PDFKit
import XCTest
@testable import Lilo

@MainActor
final class JanisPagePDFTests: AgentToolTestCase {
    func testPagePDFPrintsMultipleA4Pages() async throws {
        let number = try await agentTab(showing: """
            <section style="page-break-after: always">First printed page</section>
            <section>Second printed page</section>
            """)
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
