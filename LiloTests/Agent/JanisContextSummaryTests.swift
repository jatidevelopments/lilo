import Foundation
import XCTest
@testable import Lilo

@MainActor
final class JanisContextSummaryTests: AgentToolTestCase {
    func testSummaryFiltersIsolatedVisitsEvenInWholeBrowserMode() async throws {
        let agent = try AgentTestClient(path: socketURL)
        _ = await agent.initialize(name: "Codex")
        let session = try XCTUnwrap(control.sessions.first { $0.clientName == "Codex" })
        let allowed = try XCTUnwrap(window.createTabStateFirst(url: URL(string: "about:blank#allowed")))
        let hidden = try XCTUnwrap(window.createTabStateFirst(url: URL(string: "about:blank#hidden")))
        // Use a public fixture to exercise the tab filter independently of private-space exclusion.
        session.isolatedSpaceId = space.id
        defer { session.isolatedSpaceId = nil }
        session.explicitIsolatedTabIds.insert(allowed.id)
        for (tab, title) in [(allowed, "Allowed visit"), (hidden, "Hidden visit")] {
            control.janisRecordContextVisit(spaceId: space.id, tabId: tab.id,
                                            url: try XCTUnwrap(tab.url), title: title)
        }
        let whole = await agent.callTool("context_summary")
        XCTAssertFalse(whole.isError, whole.text)
        XCTAssertTrue(whole.text.contains("Allowed visit"))
        XCTAssertFalse(whole.text.contains("Hidden visit"))
        context.settingsStore?.set(control.janisScopeKey(session), value: "own")
        let own = await agent.callTool("context_summary")
        XCTAssertTrue(own.text.contains("Allowed visit"))
        XCTAssertFalse(own.text.contains("Hidden visit"))
        _ = try window.applyBrowserCommand(.closeTab(spaceId: space.id, tabId: allowed.id))
        let closed = await agent.callTool("context_summary")
        XCTAssertFalse(closed.text.contains("Allowed visit"))
    }

    func testSummaryUsesVisibleTabsAndLimitsPublicVisits() async throws {
        context.provisionJanisProfiles()
        let client = try AgentTestClient(path: socketURL)
        _ = await client.initialize(name: "Codex")
        let hidden = try XCTUnwrap(context.spaceManager).createSpace(name: "Private fixture", profileId: space.profileId, isPrivate: true)
        window.switchToSpace(hidden.id)
        let privateURL = try XCTUnwrap(URL(string: "https://example.com/private-fixture"))
        _ = window.createTabStateFirst(url: privateURL)
        control.janisRecordContextVisit(spaceId: hidden.id, tabId: nil, url: privateURL, title: "Hidden visit")
        window.switchToSpace(space.id)
        let tab = try XCTUnwrap(window.createTabStateFirst(url: URL(string: "about:blank#public-fixture")))
        for index in 0..<12 {
            let url = try XCTUnwrap(URL(string: "https://example.com/fixture/\(index)"))
            control.janisRecordContextVisit(spaceId: space.id, tabId: tab.id, url: url, title: "\(index)")
        }
        let reply = await client.callTool("context_summary")
        XCTAssertFalse(reply.isError, reply.text)
        XCTAssertFalse(reply.text.contains("private-fixture"))
        XCTAssertTrue(reply.text.contains("public-fixture"))
        let data = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(reply.text.utf8)) as? [String: Any])
        XCTAssertEqual((data["activeSpace"] as? [String: String])?["spaceId"], space.id.uuidString)
        let visits = try XCTUnwrap(data["recentPages"] as? [[String: String]])
        XCTAssertEqual(visits.compactMap { $0["title"] }, (2...11).reversed().map(String.init))
    }
}
