import Foundation
import XCTest
@testable import Lilo

@MainActor
final class JanisContextSummaryTests: AgentToolTestCase {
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
