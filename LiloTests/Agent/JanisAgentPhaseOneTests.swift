import WebKit
import XCTest
@testable import Lilo

// janis: Exercise the socket boundary with real Spaces and WebKit stores.
@MainActor
final class JanisAgentPhaseOneTests: AgentToolTestCase {
    override func setUp() async throws {
        try await super.setUp()
        context.provisionJanisProfiles()
    }

    private func assertFailure(
        _ reply: (text: String, isError: Bool, images: [Data], meta: [String: Any]),
        _ code: JanisToolCode, nextStep: String? = nil, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertTrue(reply.isError, reply.text, file: file, line: line)
        XCTAssertEqual(reply.meta["lilo/errorCode"] as? String, code.rawValue, file: file, line: line)
        XCTAssertEqual(reply.meta["lilo/nextStep"] as? String, nextStep ?? code.nextStep, file: file, line: line)
    }

    private func codex() async throws -> AgentTestClient {
        let client = try AgentTestClient(path: socketURL)
        _ = await client.initialize(name: "Codex")
        return client
    }

    func testWholeBrowserFiltersPrivateSpacesAndAllowsForeignStructureChanges() async throws {
        let codex = try await codex()
        let hidden = try XCTUnwrap(context.spaceManager).createSpace(name: "Private fixture", profileId: space.profileId, isPrivate: true)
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
        assertFailure(await codex.callTool("fetch", ["tabId": number, "method": "POST", "url": "/send"]), .needsUser, nextStep: "Perform this action yourself in Lilo.".localized)
        assertFailure(await codex.callTool("unclassified_tool", ["tabId": number]), .unsupported)
        let closed = await codex.callTool("tabs_close_mcp", ["tabId": number])
        XCTAssertFalse(closed.isError, closed.text)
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

    func testReportToolConsentDenialCommitAndVersionConflict() async throws {
        let (index, path, home) = try ReportsFixture.makeIndex()
        defer { try? FileManager.default.removeItem(at: home) }
        control.reportsIndex = index
        let args = ["id": ReportsIndex.reportID(path: path), "status": "done"]
        func count() throws -> Int64? {
            try index.access { db in
                try ReportsIndex.rows(db, "SELECT count(*) FROM state") { $0.integer(0) }.first
            }
        }
        let denied = Task { await client.callTool("report_status", args) }
        try await answer(false)
        let denial = await denied.value
        XCTAssertTrue(denial.isError, denial.text)
        XCTAssertEqual(denial.meta["lilo/errorCode"] as? String, "needs_user")
        XCTAssertEqual(try count(), 0)
        let allowed = Task { await client.callTool("report_status", args) }
        try await answer()
        let success = await allowed.value
        XCTAssertFalse(success.isError, success.text)
        XCTAssertEqual(try count(), 1)
        try index.access(writing: true) { db in try ReportsIndex.run(db, "DELETE FROM state") }
        let outdated = Task { await client.callTool("report_status", args) }
        let asked = await pollUntil { !self.control.pendingConsentAnswers.isEmpty }
        XCTAssertTrue(asked)
        try index.access(writing: true) { db in try ReportsIndex.run(db, "UPDATE docs SET hash='cd5678',mtime=2") }
        try await answer()
        assertFailure(await outdated.value, .conflict, nextStep: "Neue Fassung laden.")
        XCTAssertEqual(try count(), 0)
    }

    private func answer(_ granted: Bool = true) async throws {
        let asked = await pollUntil(timeout: 5) { !self.control.pendingConsentAnswers.isEmpty }
        XCTAssertTrue(asked)
        control.answerConsent(try XCTUnwrap(control.pendingConsentAnswers.keys.first), granted: granted)
    }

    private func personalTab(_ url: URL) throws -> Int {
        let tab = try XCTUnwrap(window.createTabStateFirst(url: url))
        return control.number(for: tab.id)
    }

    func testPrivateReadGrantsAreScopedToOriginAndConnection() async throws {
        let server = try await TinyHTTPServer(index: "<main>origin fixture</main>")
        let otherServer = try await TinyHTTPServer(index: "<main>other origin</main>")
        let tab = try personalTab(XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/")))
        let otherTab = try personalTab(XCTUnwrap(URL(string: "http://127.0.0.1:\(otherServer.port)/")))
        // Read only settled documents: a load that commits after the grant replaces the approved document (conflict).
        for (number, port) in [(tab, server.port), (otherTab, otherServer.port)] {
            let settled = await pollUntil { [self] in
                guard let engine = try? self.engine(forTab: number) else { return false }
                return !engine.isLoading && engine.currentURL?.port == Int(port)
            }
            XCTAssertTrue(settled)
        }
        let first = try await codex()
        let read = Task { await first.callTool("get_page_text", ["tabId": tab]) }
        try await answer()
        let firstRead = await read.value
        XCTAssertFalse(firstRead.isError, firstRead.text)
        let cached = await first.callTool("get_page_text", ["tabId": tab])
        XCTAssertFalse(cached.isError, cached.text)
        XCTAssertTrue(control.pendingConsentAnswers.isEmpty)

        let otherOrigin = Task { await first.callTool("get_page_text", ["tabId": otherTab]) }
        try await answer(false)
        assertFailure(await otherOrigin.value, .needsUser)
        let afterDenial = Task { await first.callTool("get_page_text", ["tabId": tab]) }
        try await answer()
        let restored = await afterDenial.value
        XCTAssertFalse(restored.isError, restored.text)
        let firstSession = try XCTUnwrap(control.sessions.first { $0.clientName == "Codex" })
        first.close()
        let disconnected = await pollUntil { firstSession.connection.isClosed && firstSession.janisReadOrigins.isEmpty }
        XCTAssertTrue(disconnected)

        let second = try await codex()
        let afterDisconnect = Task { await second.callTool("get_page_text", ["tabId": tab]) }
        try await answer()
        let secondRead = await afterDisconnect.value
        XCTAssertFalse(secondRead.isError, secondRead.text)
        let secondSession = try XCTUnwrap(control.sessions.first { $0.clientName == "Codex" && !$0.connection.isClosed })
        XCTAssertFalse(secondSession.janisReadOrigins.isEmpty)
        control.stopAll()
        XCTAssertTrue(secondSession.janisReadOrigins.isEmpty)
        let closed = await second.receive()
        XCTAssertNil(closed)
    }

    func testPersonalInputAsksForEveryAction() async throws {
        let switched = await switchToUserProfile()
        XCTAssertFalse(switched.isError, switched.text)
        let tab = try await newAgentTab()
        let server = try await TinyHTTPServer(index: "<main>fixture</main>")
        let engine = try engine(forTab: tab)
        engine.loadURL(try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/")))
        let loaded = await pollUntil { !engine.isLoading && engine.currentURL?.port == Int(server.port) }
        XCTAssertTrue(loaded)

        let client = try XCTUnwrap(client)
        for value in ["first", "second"] {
            let input = Task {
                await client.callTool("javascript_tool", ["tabId": tab, "text": "document.body.dataset.value = '\(value)'"])
            }
            try await answer()
            let reply = await input.value
            XCTAssertFalse(reply.isError, reply.text)
            let current = try await js("document.body.dataset.value", tab: tab) as? String
            XCTAssertEqual(current, value)
        }
    }

    func testConsequentialPersonalClickDoesNotOpenConsent() async throws {
        let switched = await switchToUserProfile()
        XCTAssertFalse(switched.isError, switched.text)
        let tab = try await newAgentTab()
        let engine = try engine(forTab: tab)
        engine.wkWebView.loadHTMLString("<button onclick=\"document.body.dataset.sent='yes'\">Send message</button>", baseURL: nil)
        let ready = await pollUntil { !engine.isLoading }
        XCTAssertTrue(ready)
        let client = try XCTUnwrap(client)
        let read = Task { await client.callTool("find", ["tabId": tab, "query": "Send message"]) }
        try await answer()
        let found = await read.value
        let range = try XCTUnwrap(found.text.range(of: #"ref_\d+"#, options: .regularExpression), found.text)
        let recorder = BridgeEventRecorder(window.bridgeRouter)
        let result = await client.callTool("computer", ["tabId": tab, "action": "left_click", "ref": String(found.text[range])])
        assertFailure(result, .needsUser, nextStep: "Perform this action yourself in Lilo.".localized)
        XCTAssertTrue(control.pendingConsentAnswers.isEmpty)
        XCTAssertFalse(recorder.events.contains { $0.name == "agentControlRequested" })
        let sent = try await js("document.body.dataset.sent === 'yes'", tab: tab) as? Bool
        XCTAssertEqual(sent, false)
    }

    func testMovingTheApprovedTabToAnotherSpaceConflicts() async throws {
        let tab = try personalTab(XCTUnwrap(URL(string: "about:blank")))
        let engine = try engine(forTab: tab)
        let target = try XCTUnwrap(context.spaceManager).createSpace(name: "Other", profileId: space.profileId)
        let codex = try await codex()
        let read = Task { await codex.callTool("get_page_text", ["tabId": tab]) }
        let asked = await pollUntil { !self.control.pendingConsentAnswers.isEmpty }
        XCTAssertTrue(asked)
        _ = try window.applyBrowserCommand(.moveTabToSpace(
            tabId: engine.id, sourceSpaceId: space.id, targetSpaceId: target.id, allowsPinnedTabs: false
        ))
        try await answer()
        assertFailure(await read.value, .conflict)
    }

    func testReplacingTheApprovedFrameConflicts() async throws {
        let switched = await switchToUserProfile()
        XCTAssertFalse(switched.isError, switched.text)
        let tab = try await newAgentTab()
        let engine = try engine(forTab: tab)
        engine.wkWebView.loadHTMLString("<iframe srcdoc='<button>Continue</button>'></iframe>", baseURL: nil)
        let loaded = await pollUntil {
            guard !engine.wkWebView.isLoading else { return false }
            return (try? await self.js("document.querySelector('iframe')?.contentDocument?.body?.textContent", tab: tab)) as? String == "Continue"
        }
        XCTAssertTrue(loaded, "The fixture must finish loading before consent is requested")
        guard loaded else { return }
        let client = try XCTUnwrap(client)
        let find = Task { await client.callTool("find", ["tabId": tab, "query": "Continue"]) }
        try await answer()
        let found = await find.value
        // Private reads are main-frame scoped. Seed a ref in the child through the fixture.
        XCTAssertFalse(found.isError, found.text)
        let frames = await AgentTools.subframes(of: engine)
        let (prefix, frame) = try XCTUnwrap(frames.first)
        let button = try await AgentTools.page(engine, "find", ["query": "Continue"], in: frame)
        let text = String(describing: button)
        let range = try XCTUnwrap(text.range(of: prefix + #"ref_\d+"#, options: .regularExpression), text)
        let click = Task {
            await client.callTool("computer", ["tabId": tab, "action": "left_click", "ref": String(text[range])])
        }
        let asked = await pollUntil { !self.control.pendingConsentAnswers.isEmpty }
        XCTAssertTrue(asked)
        _ = try await js("document.querySelector('iframe').remove(); 1", tab: tab)
        try await answer()
        assertFailure(await click.value, .conflict)
    }

    func testWorkStoreRetainsHttpOnlyCookieAndLocalStorageAcrossReopen() async throws {
        let server = try await TinyHTTPServer { request in
            var headers = ["Content-Type: text/html"]
            if request.hasPrefix("GET /seed ") {
                headers.append("Set-Cookie: persist=work-fixture; Max-Age=600; HttpOnly; Path=/")
            }
            return ("200 OK", headers, Data("<main>fixture</main>".utf8))
        }
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/seed"))
        let work = try XCTUnwrap(context.settingsStore?.get(JanisAgentPolicy.workKey).flatMap(UUID.init(uuidString:)))
        let config = WKWebViewConfiguration()
        config.websiteDataStore = WKWebsiteDataStore(forIdentifier: work)
        let web = WKWebView(frame: .zero, configuration: config)
        web.load(URLRequest(url: url))
        let ready = await pollUntil { !web.isLoading && web.url == url }
        XCTAssertTrue(ready)
        _ = try await web.evaluateJavaScript("localStorage.setItem('persist', 'work-fixture'); 1")
        let persisted = await pollUntil { await !config.websiteDataStore.dataRecords(ofTypes: [WKWebsiteDataTypeLocalStorage]).isEmpty }
        XCTAssertTrue(persisted)

        let reopened = WKWebViewConfiguration()
        reopened.websiteDataStore = WKWebsiteDataStore(forIdentifier: work)
        let cookies = await reopened.websiteDataStore.httpCookieStore.allCookies()
        XCTAssertTrue(cookies.contains { $0.name == "persist" && $0.value == "work-fixture" && $0.isHTTPOnly })
        let next = WKWebView(frame: .zero, configuration: reopened)
        next.load(URLRequest(url: url.deletingLastPathComponent().appending(path: "check")))
        let nextReady = await pollUntil { !next.isLoading && next.url != nil }
        XCTAssertTrue(nextReady)
        let stored = try await next.evaluateJavaScript("localStorage.getItem('persist')") as? String
        XCTAssertEqual(stored, "work-fixture")
    }

    func testHttpOnlyCookieMatrixAcrossProfilesAndTools() async throws {
        let server = try await TinyHTTPServer { _ in
            ("200 OK", ["Content-Type: text/html", "Set-Cookie: fixture=sealed-value; HttpOnly; Path=/"], Data("<main>fixture</main>".utf8))
        }
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/"))
        let workId = try XCTUnwrap(context.settingsStore?.get(JanisAgentPolicy.workKey))
        for (profile, selection) in [("disposable", nil), ("work", workId), ("personal", "P")] as [(String, String?)] {
            if let selection {
                let switched = await switchToUserProfile(profile: selection)
                XCTAssertFalse(switched.isError, switched.text)
            }
            let tab = try await newAgentTab()
            let engine = try engine(forTab: tab)
            engine.loadURL(url)
            let store = engine.wkWebView.configuration.websiteDataStore
            let seeded = await pollUntil {
                await store.httpCookieStore.allCookies().contains { $0.name == "fixture" && $0.isHTTPOnly }
            }
            XCTAssertTrue(seeded, profile)
            let cookies = await client.callTool("cookies", ["tabId": tab, "action": "get"])
            let devtools = await client.callTool("devtools_command", ["tabId": tab, "method": "Page.getCookies"])
            if profile == "disposable" {
                XCTAssertFalse(cookies.isError, cookies.text)
                XCTAssertTrue(cookies.text.contains("sealed-value"), cookies.text)
                XCTAssertFalse(devtools.isError, devtools.text)
                XCTAssertTrue(devtools.text.contains("sealed-value"), devtools.text)
            } else {
                assertFailure(cookies, .unsupported)
                assertFailure(devtools, .unsupported)
                assertFailure(await client.callTool("devtools_command", ["tabId": tab, "method": "DOMStorage.getDOMStorageItems"]), .unsupported)
            }
            _ = await client.callTool("network_response", ["tabId": tab, "url": url.absoluteString])
            engine.reload()
            if profile == "personal" {
                assertFailure(await client.callTool("network_response", ["tabId": tab, "url": url.absoluteString]), .unsupported)
                assertFailure(await client.callTool("network_response", ["tabId": tab, "har": true]), .unsupported)
                continue
            }
            let captured = await pollUntil {
                let response = await self.client.callTool("network_response", ["tabId": tab, "url": url.absoluteString])
                guard !response.isError, response.text.contains("200") else { return false }
                XCTAssertEqual(response.text.contains("sealed-value"), profile == "disposable", response.text)
                XCTAssertEqual(response.meta["lilo/contentTrust"] as? String, "untrusted page content")
                return true
            }
            XCTAssertTrue(captured, profile)
            let exported = await client.callTool("network_response", ["tabId": tab, "har": true])
            XCTAssertFalse(exported.isError, exported.text)
            let path = try XCTUnwrap(exported.text.components(separatedBy: "Saved the requests to ").last)
            let har = try String(contentsOfFile: path, encoding: .utf8)
            XCTAssertTrue(har.contains("127.0.0.1"), har)
            XCTAssertEqual(har.contains("sealed-value"), profile == "disposable", har)
        }
    }

    func testDisposableReconnectStartsWithEmptyStorage() async throws {
        let server = try await TinyHTTPServer(index: "<main>fixture</main>")
        let url = "http://127.0.0.1:\(server.port)/"
        let tab = try await newAgentTab()
        let nav = await client.callTool("navigate", ["tabId": tab, "url": url])
        XCTAssertFalse(nav.isError, nav.text)
        _ = try await js("document.cookie = 'gone=old'; localStorage.setItem('gone', 'old'); 1", tab: tab)
        let id = try XCTUnwrap(context.browserState.owningSpaceId(forTab: engine(forTab: tab).id))
        client.close()
        let removed = await pollUntil { self.context.spaceManager?.space(with: id) == nil }
        XCTAssertTrue(removed)

        let again = try AgentTestClient(path: socketURL)
        defer { again.close() }
        _ = await again.initialize(name: "Test Agent")
        let created = await again.callTool("tabs_create_mcp")
        let next = try XCTUnwrap(created.text.split(separator: " ").last.flatMap { Int($0) })
        let nextNav = await again.callTool("navigate", ["tabId": next, "url": url])
        XCTAssertFalse(nextNav.isError, nextNav.text)
        let stored = try await js("document.cookie === '' && localStorage.getItem('gone') === null", tab: next) as? Bool
        XCTAssertEqual(stored, true)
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
        let closed = await client.receive()
        XCTAssertNil(closed)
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
        // An unknown tool is refused before it runs, so it writes no log line (upstream: a tool that never ran writes nothing).
        assertFailure(await codex.callTool("unknown_fixture_tool"), .unsupported)
        control.actionLog.flush()
        let file = control.actionLog.directory.appending(path: AgentActionLog.clientFile("Codex") + ".jsonl")
        let last = try XCTUnwrap(String(contentsOf: file, encoding: .utf8).split(separator: "\n").last)
        let entry = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(last.utf8)) as? [String: Any])
        XCTAssertEqual(entry["tool"] as? String, "tabs_list")
        XCTAssertEqual(entry["consent"] as? String, "not_required")
        XCTAssertNotNil(entry["profile"])
        XCTAssertNotNil(entry["ts"] as? String)
        XCTAssertNotNil(entry["endedAt"] as? String)
    }

    func testReportsToolLevels() throws {
        for name in ["reports_search", "report_open", "report_status", "report_share_link"] {
            XCTAssertEqual(try JanisAgentPolicy.level(name, [:]), .read)
        }
        XCTAssertEqual(try JanisAgentPolicy.level("report_status", ["status": "done"]), .consequential)
        XCTAssertEqual(try JanisAgentPolicy.level("report_comment", [:]), .consequential)
    }

    func testEveryPublishedToolHasAnExplicitLevel() {
        for name in AgentTools.toolNames {
            XCTAssertNotNil(JanisAgentPolicy.levels[name], name)
        }
        XCTAssertEqual(Set(JanisToolCode.allCases.map(\.rawValue)),
                       ["needs_user", "not_found", "conflict", "busy", "unsupported", "unclear_outcome"])
    }
}
