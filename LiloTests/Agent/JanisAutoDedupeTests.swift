import WebKit
import XCTest
@testable import Lilo

@MainActor
final class JanisAutoDedupeTests: AgentToolTestCase {
    func testOpeningDuplicateUsesSpaceSettingAndRegistersUndo() async throws {
        let manager = try XCTUnwrap(context.spaceManager)
        let original = try XCTUnwrap(window.createTabStateFirst(url: URL(string: "about:blank#first")))
        let background = try XCTUnwrap(window.createTabStateFirst(url: URL(string: "about:blank#second"), activate: false))
        let disabled = try await control.janisAutoDedupe(tabId: background.id, commander: window)
        XCTAssertNil(disabled)
        XCTAssertEqual(context.browserState.durableTab(for: background.id)?.tab.isClosed, false)
        try manager.updateSpace(id: space.id) { $0.autoDedupe = true }
        let newest = try XCTUnwrap(window.createTabStateFirst(url: URL(string: "about:blank#third"), activate: false))
        let closed = await pollUntil {
            self.context.browserState.durableTab(for: newest.id)?.tab.isClosed != false
                && self.context.browserState.durableTab(for: background.id)?.tab.isClosed != false
        }
        XCTAssertTrue(closed)
        XCTAssertEqual(context.browserState.durableTab(for: original.id)?.tab.isClosed, false)
        let undo = try XCTUnwrap(unsafe window.window?.undoManager)
        XCTAssertTrue(undo.canUndo)
        undo.undo()
        let restored = await pollUntil {
            self.context.browserState.durableTab(for: newest.id)?.tab.isClosed == false
                && self.context.browserState.durableTab(for: background.id)?.tab.isClosed == false
        }
        XCTAssertTrue(restored)
    }

    func testAutomaticDedupeKeepsDirtyDuplicate() async throws {
        let manager = try XCTUnwrap(context.spaceManager)
        let dirty = try XCTUnwrap(window.createTabStateFirst(url: URL(string: "about:blank#dirty")))
        _ = try XCTUnwrap(window.createTabStateFirst(url: URL(string: "about:blank#current")))
        let engine = try XCTUnwrap(context.browserState.liveEngine(forTab: dirty.id))
        engine.isFormDirty = true
        try manager.updateSpace(id: space.id) { $0.autoDedupe = true }
        let batch = try await control.janisAutoDedupe(tabId: dirty.id, commander: window)
        XCTAssertNil(batch)
        XCTAssertEqual(context.browserState.durableTab(for: dirty.id)?.tab.isClosed, false)
    }
}
