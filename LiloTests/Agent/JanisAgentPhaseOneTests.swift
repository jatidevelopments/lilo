import WebKit
import XCTest
@testable import Lilo

// janis: Exercise the socket boundary with real Spaces and WebKit stores.
@MainActor
final class JanisAgentPhaseOneTests: AgentToolTestCase {
    private func assertFailure(
        _ reply: (text: String, isError: Bool, images: [Data], meta: [String: Any]),
        _ code: JanisToolCode, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertTrue(reply.isError, reply.text, file: file, line: line)
        XCTAssertEqual(reply.meta["lilo/errorCode"] as? String, code.rawValue, file: file, line: line)
        XCTAssertEqual(reply.meta["lilo/nextStep"] as? String, code.nextStep, file: file, line: line)
    }

    private func codex() async throws -> AgentTestClient {
        let client = try AgentTestClient(path: socketURL)
        _ = await client.initialize(name: "Codex")
        return client
    }

    func testWholeBrowserFiltersPrivateSpacesAndRejectsForeignWrites() async throws {
        let codex = try await codex()
        let hidden = try context.spaceManager!.createSpace(name: "Private fixture", profileId: space.profileId, isPrivate: true)
        window.switchToSpace(hidden.id)
        let hiddenTab = try XCTUnwrap(window.createTabStateFirst(url: URL(string: "about:blank#hidden-fixture")))
        let hiddenNumber = control.number(for: hiddenTab.id)
        window.switchToSpace(space.id)
        let foreign = try XCTUnwrap(window.createTabStateFirst(url: URL(string: "about:blank#visible-fixture")))
        let listing = await codex.callTool("tabs_list")
        XCTAssertFalse(listing.isError, listing.text)
        XCTAssertTrue(listing.text.contains("visible-fixture"))
        XCTAssertFalse(listing.text.contains("hidden-fixture"))
        XCTAssertFalse(listing.text.contains("Private fixture"))
        XCTAssertFalse(listing.text.contains(hidden.id.uuidString))
        XCTAssertFalse(foreign.isAgentControlled)
        let number = control.number(for: foreign.id)
        assertFailure(await codex.callTool("get_page_text", ["tabId": hiddenNumber]), .notFound)
        assertFailure(await codex.callTool("navigate", ["tabId": number, "url": "about:blank"]), .needsUser)
        assertFailure(await codex.callTool("tabs_close_mcp", ["tabId": number]), .unsupported)
        assertFailure(await codex.callTool("fetch", ["tabId": number, "method": "POST", "url": "/send"]), .unsupported)
        assertFailure(await codex.callTool("unclassified_tool", ["tabId": number]), .unsupported)
        assertFailure(await codex.callTool("browser_batch", ["actions": [["name": "tabs_close_mcp", "input": ["tabId": number]]]]), .unsupported)
    }

    func testPrivateReadDenialAndNavigationWhileApprovalIsPending() async throws {
        let codex = try await codex()
        let tab = try XCTUnwrap(window.createTabStateFirst(url: URL(string: "https://example.invalid/original")))
        let number = control.number(for: tab.id)
        let engine = try engine(forTab: number)
        engine.wkWebView.loadHTMLString("<main>fixture</main>", baseURL: URL(string: "https://example.invalid/original"))
        _ = await pollUntil { !engine.wkWebView.isLoading }
        assertFailure(await codex.callTool("cookies", ["tabId": number, "action": "get"]), .unsupported)
        assertFailure(await codex.callTool("devtools_command", ["tabId": number, "method": "Network.getCookies"]), .unsupported)
        let denied = Task { await codex.callTool("get_page_text", ["tabId": number]) }
        _ = await pollUntil { !self.control.pendingConsentAnswers.isEmpty }
        control.answerConsent(try XCTUnwrap(control.pendingConsentAnswers.keys.first), granted: false)
        assertFailure(await denied.value, .needsUser)

        let changed = Task { await codex.callTool("read_page", ["tabId": number]) }
        _ = await pollUntil { !self.control.pendingConsentAnswers.isEmpty }
        let request = try XCTUnwrap(control.pendingConsentAnswers.keys.first)
        engine.wkWebView.loadHTMLString("<main>different document</main>", baseURL: URL(string: "https://other.invalid/new"))
        let navigated = await pollUntil { !engine.wkWebView.isLoading && engine.currentURL?.host() == "other.invalid" }
        XCTAssertTrue(navigated)
        control.answerConsent(request, granted: true)
        assertFailure(await changed.value, .conflict)
    }

    func testWorkCookieRoutesAndUntrustedOutput() async throws {
        let server = try await TinyHTTPServer { _ in
            ("200 OK", ["Content-Type: text/html", "Set-Cookie: fixture=sealed-value; HttpOnly; Path=/"], Data("<main>fixture</main>".utf8))
        }
        let url = "http://127.0.0.1:\(server.port)/"
        let workId = try XCTUnwrap(context.settingsStore?.get(JanisAgentPolicy.workKey).flatMap(UUID.init(uuidString:)))
        let work = try XCTUnwrap(context.spaceManager?.spaces(for: workId).first)
        window.switchToSpace(work.id)
        let workTab = try XCTUnwrap(window.createTabStateFirst(url: URL(string: url)))
        let codex = try await codex()
        _ = await codex.callTool("tabs_list")
        let foreign = control.number(for: workTab.id)
        let text = await codex.callTool("get_page_text", ["tabId": foreign])
        XCTAssertFalse(text.isError, text.text)
        XCTAssertEqual(text.meta["lilo/contentTrust"] as? String, "untrusted page content")
        let blocked: [(String, [String: Any])] = [
            ("cookies", ["action": "get"]),
            ("devtools_command", ["method": "Page.getCookies"]),
            ("devtools_command", ["method": "DOMStorage.getDOMStorageItems"]),
            ("devtools_events", [:])
        ]
        for (tool, arguments) in blocked {
            assertFailure(await codex.callTool(tool, arguments.merging(["tabId": foreign] as [String: Any]) { _, new in new }), .unsupported)
        }

        // The first request attaches the inspector. Reload from the user's window, then
        // ask for the response that contains both request and response headers.
        _ = await codex.callTool("network_response", ["tabId": foreign, "url": url])
        let workEngine = try engine(forTab: foreign)
        workEngine.reload()
        let captured = await pollUntil {
            let response = await codex.callTool("network_response", ["tabId": foreign, "url": url])
            guard !response.isError else { return false }
            XCTAssertFalse(response.text.lowercased().contains("set-cookie"))
            XCTAssertFalse(response.text.contains("sealed-value"))
            return true
        }
        XCTAssertTrue(captured)

        let disposable = try await newAgentTab()
        let navigation = await client.callTool("navigate", ["tabId": disposable, "url": url])
        XCTAssertFalse(navigation.isError, navigation.text)
        let cookies = await client.callTool("cookies", ["tabId": disposable, "action": "get"])
        XCTAssertTrue(cookies.text.contains("sealed-value"), cookies.text)
        let disposableEngine = try engine(forTab: disposable)
        XCTAssertTrue(workEngine.wkWebView.configuration.websiteDataStore.isPersistent)
        XCTAssertFalse(disposableEngine.wkWebView.configuration.websiteDataStore.isPersistent)
    }

    func testConnectionsUseDifferentStoresAndStopBlocksNewCalls() async throws {
        let other = try await codex()
        let first = try await newAgentTab()
        let created = await other.callTool("tabs_create_mcp")
        let second = try XCTUnwrap(created.text.split(separator: " ").last.flatMap { Int($0) })
        let firstEngine = try engine(forTab: first)
        let secondEngine = try engine(forTab: second)
        XCTAssertFalse(firstEngine.wkWebView.configuration.websiteDataStore === secondEngine.wkWebView.configuration.websiteDataStore)
        let firstSpace = try XCTUnwrap(context.browserState.owningSpaceId(forTab: firstEngine.id))
        let secondSpace = try XCTUnwrap(context.browserState.owningSpaceId(forTab: secondEngine.id))
        XCTAssertNotEqual(firstSpace, secondSpace)
        other.close()
        let removed = await pollUntil { self.context.spaceManager?.space(with: secondSpace) == nil }
        XCTAssertTrue(removed)
        XCTAssertNotNil(context.spaceManager?.space(with: firstSpace))
        let start = ContinuousClock.now
        control.stopAll()
        XCTAssertLessThan(start.duration(to: .now), .seconds(1))
        assertFailure(await client.callTool("tabs_list"), .needsUser)
    }

    func testStopAfterJavaScriptWasSentReturnsUnclearOutcome() async throws {
        let tab = try await agentTab(showing: "<main>fixture</main>")
        let running = Task { await client.callTool("javascript_tool", [
            "tabId": tab, "text": "document.body.dataset.sent = 'yes'; await new Promise(() => {})"
        ]) }
        let sent = await pollUntil { (try? await self.js("document.body.dataset.sent", tab: tab) as? String) == "yes" }
        XCTAssertTrue(sent)
        control.stopAll()
        assertFailure(await running.value, .unclearOutcome)
    }

    func testPerProgramScopeAndActionLog() async throws {
        let codex = try await codex()
        let session = try XCTUnwrap(control.sessions.first { $0.clientName == "Codex" })
        XCTAssertTrue(control.janisWholeBrowser(session))
        context.settingsStore?.set(control.janisScopeKey(session), value: "own")
        XCTAssertFalse(control.janisWholeBrowser(session))
        let listing = await codex.callTool("tabs_list")
        XCTAssertFalse(listing.text.contains(space.id.uuidString))
        context.settingsStore?.set(control.janisScopeKey(session), value: "whole")
        let visible = await codex.callTool("tabs_list")
        XCTAssertTrue(visible.text.contains(space.id.uuidString))
        assertFailure(await codex.callTool("unknown_fixture_tool"), .unsupported)
        control.actionLog.flush()
        let file = control.actionLog.directory.appending(path: AgentActionLog.clientFile("Codex") + ".jsonl")
        let last = try XCTUnwrap(String(contentsOf: file, encoding: .utf8).split(separator: "\n").last)
        let entry = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(last.utf8)) as? [String: Any])
        XCTAssertEqual(entry["tool"] as? String, "unknown_fixture_tool")
        XCTAssertEqual(entry["code"] as? String, "unsupported")
        XCTAssertEqual(entry["consent"] as? String, "not_required")
        XCTAssertNotNil(entry["profile"])
        XCTAssertNotNil(entry["ts"] as? String)
        XCTAssertNotNil(entry["endedAt"] as? String)
    }

    func testEveryPublishedToolHasAnExplicitLevel() {
        for name in AgentTools.toolNames {
            XCTAssertNotNil(JanisAgentPolicy.levels[name], name)
        }
        XCTAssertEqual(Set(JanisToolCode.allCases.map(\.rawValue)),
                       ["needs_user", "not_found", "conflict", "busy", "unsupported", "unclear_outcome"])
    }
}
