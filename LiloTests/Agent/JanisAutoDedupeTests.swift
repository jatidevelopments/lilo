import WebKit
import XCTest
@testable import Lilo

@MainActor
final class JanisAutoDedupeTests: AgentToolTestCase {
    func testOpeningDuplicateUsesSpaceSettingAndRegistersUndo() async throws {
        let manager = try XCTUnwrap(context.spaceManager)
        let target = try manager.createSpace(name: "Automatic dedupe fixture", profileId: space.profileId)
        context.browserState.storeSpace(id: target.id, snapshot: window.restoredSpaceSnapshot(for: target))
        let original = try XCTUnwrap(window.createTabStateFirst(url: URL(string: "https://example.test/fixture#first"), inSpace: target.id))
        _ = try window.applyBrowserCommand(.activateTab(spaceId: target.id, tabId: original.id))
        let background = try XCTUnwrap(window.createTabStateFirst(url: URL(string: "https://example.test/fixture#second"), inSpace: target.id))
        let disabled = try await control.janisAutoDedupe(tabId: background.id, commander: window)
        XCTAssertNil(disabled)
        XCTAssertEqual(context.browserState.durableTab(for: background.id)?.tab.isClosed, false)
        try manager.updateSpace(id: target.id) { $0.autoDedupe = true }
        let newest = try XCTUnwrap(window.createTabStateFirst(url: URL(string: "https://example.test/fixture#third"), inSpace: target.id))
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
        let server = try await TinyHTTPServer(index: "<title>Dirty fixture</title>")
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/dirty"))
        let dirty = try XCTUnwrap(window.createTabStateFirst(url: url))
        let engine = try XCTUnwrap(context.browserState.liveEngine(forTab: dirty.id))
        let loaded = await pollUntil { engine.wkWebView.title == "Dirty fixture" }
        XCTAssertTrue(loaded)
        _ = try XCTUnwrap(window.createTabStateFirst(url: url))
        engine.isFormDirty = true
        try manager.updateSpace(id: space.id) { $0.autoDedupe = true }
        let batch = try await control.janisAutoDedupe(tabId: dirty.id, commander: window)
        XCTAssertNil(batch)
        XCTAssertEqual(context.browserState.durableTab(for: dirty.id)?.tab.isClosed, false)
    }

    func testAutomaticDedupeUsesRedirectDestination() async throws {
        let server = try await TinyHTTPServer { path in
            if path.hasPrefix("GET /redirect ") { return ("302 Found", ["Location: /destination"], Data()) }
            return ("200 OK", ["Content-Type: text/html"], Data("<title>Destination</title>".utf8))
        }
        let base = "http://127.0.0.1:\(server.port)"
        let old = try XCTUnwrap(window.createTabStateFirst(url: URL(string: base + "/destination")))
        let loaded = await pollUntil { self.context.browserState.liveEngine(forTab: old.id)?.wkWebView.title == "Destination" }
        XCTAssertTrue(loaded)
        try XCTUnwrap(context.spaceManager).updateSpace(id: space.id) { $0.autoDedupe = true }
        let current = try XCTUnwrap(window.createTabStateFirst(url: URL(string: base + "/redirect")))
        let deduped = await pollUntil { self.context.browserState.durableTab(for: old.id)?.tab.isClosed != false }
        XCTAssertTrue(deduped)
        XCTAssertEqual(context.browserState.durableTab(for: current.id)?.tab.url?.path, "/destination")
    }

    func testAutomaticDedupeChecksBeforeUnloadBeforeCommitting() async throws {
        let manager = try XCTUnwrap(context.spaceManager)
        let server = try await TinyHTTPServer { _ in
            ("200 OK", ["Content-Type: text/html"], Data("<title>Fixture</title>".utf8))
        }
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/fixture"))
        let old = try XCTUnwrap(window.createTabStateFirst(url: url))
        let engine = try XCTUnwrap(context.browserState.liveEngine(forTab: old.id))
        let loaded = await pollUntil { engine.wkWebView.title == "Fixture" }
        XCTAssertTrue(loaded)
        _ = try await engine.wkWebView.evaluateJavaScript("window.unloadCalls = 0; window.onbeforeunload = event => { window.unloadCalls++; event.preventDefault(); event.returnValue = ''; }; true")
        let current = try XCTUnwrap(window.createTabStateFirst(url: url))
        try manager.updateSpace(id: space.id) { $0.autoDedupe = true }
        do {
            let batch = try await control.janisAutoDedupe(tabId: current.id, commander: window)
            XCTAssertNil(batch)
        } catch let error as AgentToolError {
            XCTAssertEqual(error.code, "conflict")
        }
        XCTAssertEqual(context.browserState.durableTab(for: old.id)?.tab.isClosed, false)
        let calls = try await engine.wkWebView.evaluateJavaScript("window.unloadCalls") as? Int
        XCTAssertGreaterThan(calls ?? 0, 0)
        _ = try await engine.wkWebView.evaluateJavaScript("window.onbeforeunload = null; true")
        let unguarded = try await control.janisAutoDedupe(tabId: current.id, commander: window)
        XCTAssertNotNil(unguarded)
        XCTAssertNotEqual(context.browserState.durableTab(for: old.id)?.tab.isClosed, false)
    }
}
