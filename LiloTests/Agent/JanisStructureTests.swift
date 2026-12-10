import XCTest
@testable import Lilo

@MainActor
final class JanisStructureTests: AgentToolTestCase {
    func testTabsMoveCommitsAndMissingTabReturnsCurrentIDs() async throws {
        let client = try AgentTestClient(path: socketURL)
        _ = await client.initialize(name: "Codex")
        let manager = try XCTUnwrap(context.spaceManager)
        let destination = try manager.createSpace(name: "Destination", profileId: space.profileId)
        let tab = try XCTUnwrap(window.createTabStateFirst(url: URL(string: "about:blank#move")))
        let number = control.number(for: tab.id)
        let missing = await client.callTool("tabs_move", ["tabIds": [Int.max], "spaceId": destination.id.uuidString])
        XCTAssertEqual(missing.meta["lilo/errorCode"] as? String, "not_found")
        XCTAssertTrue(missing.text.contains(String(number)))
        let moved = await client.callTool("tabs_move", ["tabIds": [number], "spaceId": destination.id.uuidString])
        XCTAssertFalse(moved.isError, moved.text)
        XCTAssertTrue(moved.text.contains("batchId"))
        XCTAssertEqual(context.browserState.owningSpaceId(forTab: tab.id), destination.id)
    }

    func testTabsMoveReportsBusyDuringSidebarDrag() async throws {
        let client = try AgentTestClient(path: socketURL)
        _ = await client.initialize(name: "Codex")
        let coordinator = try XCTUnwrap(context.sessionPersistenceCoordinator)
        let tab = try XCTUnwrap(window.createTabStateFirst(url: URL(string: "about:blank#drag")))
        coordinator.setSidebarDragActive(true, in: window)
        defer { coordinator.setSidebarDragActive(false, in: window) }
        let reply = await client.callTool("tabs_move", ["tabIds": [control.number(for: tab.id)], "spaceId": space.id.uuidString])
        XCTAssertEqual(reply.meta["lilo/errorCode"] as? String, "busy")
    }
}
