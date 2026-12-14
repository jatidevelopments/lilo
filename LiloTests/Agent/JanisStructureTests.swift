import WebKit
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

    func testFolderCreateRenameAndDeleteRequireAnEmptyFolder() async throws {
        let client = try AgentTestClient(path: socketURL)
        _ = await client.initialize(name: "Codex")
        let args = ["spaceId": space.id.uuidString]
        let created = await client.callTool("folder_create", args.merging(["name": "Fixture"]) { _, new in new })
        XCTAssertFalse(created.isError, created.text)
        let folders = context.browserState.structuralProjection(forSpace: space.id)?.folders ?? []
        let folder = try XCTUnwrap(folders.first { $0.name == "Fixture" })
        let folderArgs = ["spaceId": space.id.uuidString, "folderId": folder.id.uuidString]
        let renamed = await client.callTool("folder_rename", folderArgs.merging(["name": "Renamed"]) { _, new in new })
        XCTAssertFalse(renamed.isError, renamed.text)
        XCTAssertEqual(context.browserState.space(id: space.id)?.spaceTab.folder(id: folder.id)?.name, "Renamed")
        let tab = try XCTUnwrap(window.createTabStateFirst(url: URL(string: "about:blank#folder")))
        let moved = await client.callTool("tabs_move", [
            "tabIds": [control.number(for: tab.id)], "spaceId": space.id.uuidString, "folderId": folder.id.uuidString
        ])
        XCTAssertFalse(moved.isError, moved.text)
        let nonempty = await client.callTool("folder_delete", folderArgs)
        XCTAssertEqual(nonempty.meta["lilo/errorCode"] as? String, "conflict")
        XCTAssertTrue(nonempty.text.contains("1"))
        let removed = await client.callTool("tabs_move", ["tabIds": [control.number(for: tab.id)], "spaceId": space.id.uuidString])
        XCTAssertFalse(removed.isError, removed.text)
        let deleted = await client.callTool("folder_delete", folderArgs)
        XCTAssertFalse(deleted.isError, deleted.text)
        XCTAssertNil(context.browserState.space(id: space.id)?.spaceTab.folder(id: folder.id))
    }

    func testTabsCloseRejectsTheWholeListWhenATabIsMissing() async throws {
        let client = try AgentTestClient(path: socketURL)
        _ = await client.initialize(name: "Codex")
        let tab = try XCTUnwrap(window.createTabStateFirst(url: URL(string: "about:blank#close")))
        let number = control.number(for: tab.id)
        let rejected = await client.callTool("tabs_close", ["tabIds": [number, Int.max]])
        XCTAssertEqual(rejected.meta["lilo/errorCode"] as? String, "not_found")
        XCTAssertEqual(context.browserState.durableTab(for: tab.id)?.1.isClosed, false)
        let closed = await client.callTool("tabs_close", ["tabIds": [number]])
        XCTAssertFalse(closed.isError, closed.text)
        XCTAssertNotEqual(context.browserState.durableTab(for: tab.id)?.1.isClosed, false)
    }

    func testTabsCloseRejectsTheWholeListWhenOneTabHasUnsavedInput() async throws {
        let client = try AgentTestClient(path: socketURL)
        _ = await client.initialize(name: "Codex")
        let clean = try XCTUnwrap(window.createTabStateFirst(url: URL(string: "about:blank#clean"), activate: false))
        let dirty = try XCTUnwrap(window.createTabStateFirst(url: URL(string: "about:blank#dirty")))
        let engine = try XCTUnwrap(context.browserState.liveEngine(forTab: dirty.id))
        engine.isFormDirty = true
        let rejected = await client.callTool("tabs_close", ["tabIds": [control.number(for: clean.id), control.number(for: dirty.id)]])
        XCTAssertEqual(rejected.meta["lilo/errorCode"] as? String, "conflict")
        XCTAssertNotNil(rejected.meta["lilo/nextStep"])
        XCTAssertEqual(context.browserState.durableTab(for: clean.id)?.1.isClosed, false)
        XCTAssertEqual(context.browserState.durableTab(for: dirty.id)?.1.isClosed, false)
    }

    func testTabsCloseRejectsPagesWithBeforeUnloadHandlers() async throws {
        let client = try AgentTestClient(path: socketURL)
        _ = await client.initialize(name: "Codex")
        let page = "data:text/html,<script>addEventListener('beforeunload',event=>event.preventDefault());</script>"
        let tab = try XCTUnwrap(window.createTabStateFirst(url: URL(string: page)))
        let engine = try XCTUnwrap(context.browserState.liveEngine(forTab: tab.id))
        let activated = await pollUntil {
            (try? await engine.wkWebView.evaluateJavaScript("document.readyState === 'complete' && location.protocol === 'data:'")) as? Bool == true
        }
        XCTAssertTrue(activated)
        let reply = await client.callTool("tabs_close", ["tabIds": [control.number(for: tab.id)]])
        XCTAssertEqual(reply.meta["lilo/errorCode"] as? String, "conflict")
        XCTAssertEqual(context.browserState.durableTab(for: tab.id)?.1.isClosed, false)
    }

    func testTabsMoveRejectsAnotherProfile() async throws {
        let client = try AgentTestClient(path: socketURL)
        _ = await client.initialize(name: "Codex")
        let manager = try XCTUnwrap(context.spaceManager)
        let profiles = try XCTUnwrap(context.profileManager)
        let otherProfile = try profiles.createProfile(name: "Other profile")
        let destination = try manager.createSpace(name: "Other profile Space", profileId: otherProfile.id)
        let tab = try XCTUnwrap(window.createTabStateFirst(url: URL(string: "about:blank#profile")))
        let reply = await client.callTool("tabs_move", [
            "tabIds": [control.number(for: tab.id)], "spaceId": destination.id.uuidString
        ])
        XCTAssertEqual(reply.meta["lilo/errorCode"] as? String, "conflict")
        XCTAssertEqual(reply.meta["lilo/nextStep"] as? String, "Choose a destination in the same profile.".localized)
        XCTAssertEqual(context.browserState.owningSpaceId(forTab: tab.id), space.id)
    }

    func testStructureBatchRollsBackInvalidLaterStepAndCommitsValidSteps() async throws {
        let client = try AgentTestClient(path: socketURL)
        _ = await client.initialize(name: "Codex")
        let tab = try XCTUnwrap(window.createTabStateFirst(url: URL(string: "about:blank#batch")))
        let folder: [String: Any] = ["name": "folder_create", "input": ["spaceId": space.id.uuidString, "name": "Batch"]]
        let invalid: [String: Any] = ["name": "tabs_close", "input": ["tabIds": [Int.max]]]
        let rejected = await client.callTool("structure_batch", ["steps": [folder, invalid]])
        XCTAssertTrue(rejected.isError)
        XCTAssertFalse(context.browserState.structuralProjection(forSpace: space.id)?.folders.contains { $0.name == "Batch" } ?? true)
        let close: [String: Any] = ["name": "tabs_close", "input": ["tabIds": [control.number(for: tab.id)]]]
        let committed = await client.callTool("structure_batch", ["steps": [folder, close]])
        XCTAssertFalse(committed.isError, committed.text)
        XCTAssertTrue(committed.text.contains("batchId"))
        XCTAssertTrue(context.browserState.structuralProjection(forSpace: space.id)?.folders.contains { $0.name == "Batch" } ?? false)
        XCTAssertNotEqual(context.browserState.durableTab(for: tab.id)?.1.isClosed, false)
    }

    func testTwoConnectionsPlanningOnOneRevisionConfirmExactlyOneBatch() async throws {
        let first = try AgentTestClient(path: socketURL)
        let second = try AgentTestClient(path: socketURL)
        _ = await first.initialize(name: "Codex")
        _ = await second.initialize(name: "Codex")
        let coordinator = try XCTUnwrap(context.sessionPersistenceCoordinator)
        let profileId = space.profileId
        // A tab-free Space keeps background navigation writes out of this two-client race.
        let manager = try XCTUnwrap(context.spaceManager)
        let fixture = try manager.createSpace(name: "Concurrent folders", profileId: profileId)
        let spaceId = fixture.id
        context.browserState.storeSpace(id: spaceId, snapshot: window.restoredSpaceSnapshot(for: fixture))
        coordinator.setSidebarDragActive(true, in: window)
        defer { coordinator.setSidebarDragActive(false, in: window) }
        let call: @Sendable (AgentTestClient, String) async -> (isError: Bool, code: String?, nextStep: String?, text: String) = { client, name in
            let reply = await client.callTool("folder_create", ["spaceId": spaceId.uuidString, "name": name])
            return (reply.isError, reply.meta["lilo/errorCode"] as? String, reply.meta["lilo/nextStep"] as? String, reply.text)
        }
        let firstCall = Task { await call(first, "First") }
        let secondCall = Task { await call(second, "Second") }
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(3)
        while coordinator.waitingStructureBatches < 2, clock.now < deadline {
            try await clock.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(coordinator.waitingStructureBatches, 2)
        let before = try coordinator.structureRevisions(for: [spaceId], inProfile: profileId)
        coordinator.setSidebarDragActive(false, in: window)
        let firstReply = await firstCall.value
        let secondReply = await secondCall.value
        let replies = [firstReply, secondReply]
        XCTAssertEqual(replies.filter { !$0.isError }.count, 1, replies.map(\.text).joined(separator: "\n"))
        let rejected = try XCTUnwrap(replies.first { $0.isError })
        XCTAssertEqual(rejected.code, "conflict")
        XCTAssertEqual(rejected.nextStep, "Load the current tab list.".localized)
        let after = try coordinator.structureRevisions(for: [spaceId], inProfile: profileId)
        XCTAssertEqual(try XCTUnwrap(after[spaceId]).committed, try XCTUnwrap(before[spaceId]).committed + 1)
    }

    func testUndoMoveAndDedupeAfterLoadedPagesUpdate() async throws {
        let server = try await TinyHTTPServer { _ in
            ("200 OK", ["Content-Type: text/html"], Data("<title>Loaded</title>".utf8))
        }
        let client = try AgentTestClient(path: socketURL)
        _ = await client.initialize(name: "Codex")
        let spaceId = space.id.uuidString
        let tabs = try (1...3).map { index in
            try XCTUnwrap(window.createTabStateFirst(url: URL(string: "http://127.0.0.1:\(server.port)/\(index)")))
        }
        let engine = try XCTUnwrap(context.browserState.liveEngine(forTab: tabs[2].id))
        let loaded = await pollUntil { engine.wkWebView.title == "Loaded" }
        XCTAssertTrue(loaded)
        let before = context.browserState.structuralProjection(forSpace: space.id)?.tabs.map(\.id)
        let folder = await client.callTool("folder_create", ["spaceId": spaceId, "name": "A5"])
        XCTAssertFalse(folder.isError, folder.text)
        let object = try JSONSerialization.jsonObject(with: Data(folder.text.utf8)) as? [String: String]
        let folderId = try XCTUnwrap(object?["folderId"])
        let move: [String: Any] = ["name": "tabs_move", "input": [
            "tabIds": tabs.prefix(2).map { control.number(for: $0.id) }, "spaceId": spaceId, "folderId": folderId
        ]]
        let dedupe: [String: Any] = ["name": "tabs_dedupe", "input": ["spaceId": spaceId]]
        let coordinator = try XCTUnwrap(context.sessionPersistenceCoordinator)
        coordinator.setSidebarDragActive(true, in: window)
        defer { coordinator.setSidebarDragActive(false, in: window) }
        let pending = Task { () -> (isError: Bool, text: String) in
            let reply = await client.callTool("structure_batch", ["steps": [move, dedupe]])
            return (reply.isError, reply.text)
        }
        let waiting = await pollUntil { coordinator.waitingStructureBatches == 1 }
        XCTAssertTrue(waiting)
        _ = try await engine.wkWebView.evaluateJavaScript("document.title = 'Updated after load'; history.replaceState(null, '', '/updated'); true")
        let updated = await pollUntil {
            self.context.browserState.durableTab(for: tabs[2].id)?.1.title == "Updated after load"
        }
        XCTAssertTrue(updated)
        coordinator.setSidebarDragActive(false, in: window)
        let batch = await pending.value
        XCTAssertFalse(batch.isError, batch.text)
        let batchObject = try JSONSerialization.jsonObject(with: Data(batch.text.utf8)) as? [String: String]
        XCTAssertEqual(batchObject?["closed"], "0")

        window.activateTabStateFirst(id: tabs[0].id)
        let movedEngine = try XCTUnwrap(context.browserState.liveEngine(forTab: tabs[0].id))
        let movedLoaded = await pollUntil { movedEngine.wkWebView.title == "Loaded" }
        XCTAssertTrue(movedLoaded)
        _ = try await movedEngine.wkWebView.evaluateJavaScript("document.title = 'Moved page'; true")
        let movedUpdated = await pollUntil {
            self.context.browserState.durableTab(for: tabs[0].id)?.1.title == "Moved page"
        }
        XCTAssertTrue(movedUpdated)
        _ = await client.callTool("tabs_list", [:])
        let undone = await client.callTool("batch_undo", ["batchId": try structureBatchID(batch.text)])
        XCTAssertFalse(undone.isError, undone.text)
        let removed = await client.callTool("batch_undo", ["batchId": try structureBatchID(folder.text)])
        XCTAssertFalse(removed.isError, removed.text)
        XCTAssertEqual(context.browserState.structuralProjection(forSpace: space.id)?.tabs.map(\.id), before)
        XCTAssertNil(context.browserState.space(id: space.id)?.spaceTab.folder(id: try XCTUnwrap(UUID(uuidString: folderId))))
        XCTAssertEqual(context.browserState.durableTab(for: tabs[2].id)?.1.title, "Updated after load")
        XCTAssertEqual(context.browserState.durableTab(for: tabs[2].id)?.1.url?.path, "/updated")
        XCTAssertEqual(context.browserState.durableTab(for: tabs[0].id)?.1.title, "Moved page")
        XCTAssertEqual(context.browserState.spaceTabState(forSpace: space.id)?.activeTabId, tabs[0].id)
    }

    func testUndoRejectsDifferentConnectionAndRestoresArchiveBatch() async throws {
        let client = try AgentTestClient(path: socketURL)
        let other = try AgentTestClient(path: socketURL)
        _ = await client.initialize(name: "Codex")
        _ = await other.initialize(name: "Codex")
        let tab = try XCTUnwrap(window.createTabStateFirst(url: URL(string: "about:blank#undo"), activate: false))
        let archived = await client.callTool("tabs_archive", ["tabIds": [control.number(for: tab.id)]])
        XCTAssertFalse(archived.isError, archived.text)
        let batchId = try structureBatchID(archived.text)
        let denied = await other.callTool("batch_undo", ["batchId": batchId])
        XCTAssertEqual(denied.meta["lilo/errorCode"] as? String, "conflict")
        let undone = await client.callTool("batch_undo", ["batchId": batchId])
        XCTAssertFalse(undone.isError, undone.text)
        XCTAssertEqual(context.browserState.durableTab(for: tab.id)?.1.isClosed, false)
        XCTAssertFalse(context.tabArchive.entries.contains { $0.url == tab.url })
        let repeated = await client.callTool("batch_undo", ["batchId": batchId])
        XCTAssertEqual(repeated.meta["lilo/errorCode"] as? String, "conflict")
    }

    func testUndoRejectsRevokedFolderAccessInAStillVisibleSpace() async throws {
        let client = try AgentTestClient(path: socketURL)
        _ = await client.initialize(name: "Codex")
        let session = try XCTUnwrap(control.sessions.first { $0.clientName == "Codex" })
        session.profileId = space.profileId
        let destination = try control.agentSpace(in: space.profileId).space
        let created = await client.callTool("folder_create", ["spaceId": destination.id.uuidString, "name": "Unshared"])
        XCTAssertFalse(created.isError, created.text)
        let batchId = try structureBatchID(created.text)
        context.settingsStore?.set(control.janisScopeKey(session), value: "own")
        XCTAssertTrue(control.janisVisibleSpaces(session).contains { $0.0.id == destination.id })
        let reply = await client.callTool("batch_undo", ["batchId": batchId])
        XCTAssertEqual(reply.meta["lilo/errorCode"] as? String, "conflict")
        XCTAssertTrue(context.browserState.structuralProjection(forSpace: destination.id)?.folders
            .contains { $0.name == "Unshared" } == true)
    }

    func testUndoReportsConflictAfterFolderChanges() async throws {
        let client = try AgentTestClient(path: socketURL)
        _ = await client.initialize(name: "Codex")
        let created = await client.callTool("folder_create", ["spaceId": space.id.uuidString, "name": "Before"])
        XCTAssertFalse(created.isError, created.text)
        let batchId = try structureBatchID(created.text)
        let folder = try XCTUnwrap(context.browserState.structuralProjection(forSpace: space.id)?.folders.first { $0.name == "Before" })
        let renamed = await client.callTool("folder_rename", [
            "spaceId": space.id.uuidString, "folderId": folder.id.uuidString, "name": "After"
        ])
        XCTAssertFalse(renamed.isError, renamed.text)
        let undone = await client.callTool("batch_undo", ["batchId": batchId])
        XCTAssertEqual(undone.meta["lilo/errorCode"] as? String, "conflict")
        XCTAssertEqual(undone.meta["lilo/nextStep"] as? String, "Load the current tab list.".localized)
        XCTAssertEqual(context.browserState.space(id: space.id)?.spaceTab.folder(id: folder.id)?.name, "After")
    }

    func testCheckpointRestoresFolderReusesOpenURLAndArchivesNewerTab() async throws {
        let client = try AgentTestClient(path: socketURL)
        _ = await client.initialize(name: "Codex")
        let scope = ["profileId": space.profileId.uuidString]
        let folder = await client.callTool("folder_create", ["spaceId": space.id.uuidString, "name": "Checkpoint folder"])
        let folderObject = try JSONSerialization.jsonObject(with: Data(folder.text.utf8)) as? [String: String]
        let folderId = try XCTUnwrap(folderObject?["folderId"])
        let url = try XCTUnwrap(URL(string: "about:blank#checkpoint"))
        let old = try XCTUnwrap(window.createTabStateFirst(url: url, activate: false))
        let saved = await client.callTool("checkpoint_create", scope)
        XCTAssertFalse(saved.isError, saved.text)
        let object = try JSONSerialization.jsonObject(with: Data(saved.text.utf8)) as? [String: String]
        let id = try XCTUnwrap(object?["checkpointId"])
        let list = await client.callTool("checkpoint_list", scope)
        XCTAssertTrue(list.text.contains(id))
        _ = await client.callTool("folder_delete", ["spaceId": space.id.uuidString, "folderId": folderId])
        _ = await client.callTool("tabs_close", ["tabIds": [control.number(for: old.id)]])
        let existing = try XCTUnwrap(window.createTabStateFirst(url: url, activate: false))
        let newer = try XCTUnwrap(window.createTabStateFirst(url: URL(string: "about:blank#newer"), activate: false))
        let restored = await client.callTool("checkpoint_restore", scope.merging(["checkpointId": id]) { _, new in new })
        XCTAssertFalse(restored.isError, restored.text)
        let projection = try XCTUnwrap(context.browserState.structuralProjection(forSpace: space.id))
        XCTAssertEqual(projection.tabs.filter { $0.url == url && !$0.isClosed }.map(\.id), [existing.id])
        XCTAssertTrue(projection.folders.contains { $0.id.uuidString == folderId })
        XCTAssertTrue(context.tabArchive.entries.contains { $0.url == newer.url })
        let undone = await client.callTool("batch_undo", ["batchId": try structureBatchID(restored.text)])
        XCTAssertFalse(undone.isError, undone.text)
    }

    func testCheckpointRestoreReusesTabMovedToSpaceCreatedAfterCheckpoint() async throws {
        let client = try AgentTestClient(path: socketURL)
        _ = await client.initialize(name: "Codex")
        let scope = ["profileId": space.profileId.uuidString]
        let tab = try XCTUnwrap(window.createTabStateFirst(url: URL(string: "about:blank#moved"), activate: false))
        let saved = await client.callTool("checkpoint_create", scope)
        let result = try JSONSerialization.jsonObject(with: Data(saved.text.utf8)) as? [String: String]
        let checkpoint = try XCTUnwrap(result?["checkpointId"])
        let manager = try XCTUnwrap(context.spaceManager)
        let other = try manager.createSpace(name: "After checkpoint", profileId: space.profileId)
        let moved = await client.callTool("tabs_move", [
            "tabIds": [control.number(for: tab.id)], "spaceId": other.id.uuidString
        ])
        XCTAssertFalse(moved.isError, moved.text)
        let restored = await client.callTool("checkpoint_restore", [
            "profileId": space.profileId.uuidString, "checkpointId": checkpoint
        ])
        XCTAssertFalse(restored.isError, restored.text)
        XCTAssertEqual(context.browserState.owningSpaceId(forTab: tab.id), space.id)
        XCTAssertFalse(context.tabArchive.entries.contains { $0.url == tab.url })
    }

    func testCheckpointRetentionAndProfileIsolation() throws {
        let manager = try XCTUnwrap(context.dbManager)
        let store = try SpaceTabStateStore(dbPool: manager.pool(for: space.profileId))
        let otherID = try XCTUnwrap(context.profileManager).createProfile(name: "Other checkpoint profile").id
        let other = try SpaceTabStateStore(dbPool: manager.pool(for: otherID))
        let now = Date()
        let old = try XCTUnwrap(store.saveCheckpoint([], now: now.addingTimeInterval(-172_801), automatic: false))
        let recent = try XCTUnwrap(store.saveCheckpoint([], now: now.addingTimeInterval(-7_200), automatic: false))
        XCTAssertNil(try store.checkpoint(old, now: now))
        XCTAssertNotNil(try store.checkpoint(recent, now: now))
        XCTAssertNil(try other.checkpoint(recent, now: now))
        XCTAssertNotNil(try store.saveCheckpoint([], now: now, automatic: true))
        XCTAssertNil(try store.saveCheckpoint([], now: now.addingTimeInterval(599), automatic: true))
        XCTAssertNotNil(try store.saveCheckpoint([], now: now.addingTimeInterval(600), automatic: true))
    }

    func testRulesF1InvalidLineKeepsLastValidRulesActive() async throws {
        let file = try rulesFile("""
        - url: "*.ryla.ai"
          space: "Destination"
        """)
        defer { try? FileManager.default.removeItem(at: file) }
        let client = try AgentTestClient(path: socketURL)
        _ = await client.initialize(name: "Codex")
        let destination = try XCTUnwrap(context.spaceManager).createSpace(name: "Destination", profileId: space.profileId)
        let input = ["url": "https://app.ryla.ai"]
        let valid = await client.callTool("rules_explain", input)
        XCTAssertTrue(valid.text.contains("Destination"))
        try """
        - url: "*.ryla.ai"
          space: [broken
        """.write(to: file, atomically: true, encoding: .utf8)
        let tab = try XCTUnwrap(window.createTabStateFirst(url: URL(string: "https://app.ryla.ai"), activate: false))
        let explain = await client.callTool("rules_explain", input)
        XCTAssertTrue(explain.text.contains(unsafe String(format: "rules.yaml line %lld: invalid rule or unreadable file".localized, Int64(2))))
        XCTAssertTrue(explain.text.contains("Destination"))
        XCTAssertEqual(control.janisRules.invalidLine, 2)
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while context.browserState.owningSpaceId(forTab: tab.id) != destination.id, clock.now < deadline {
            try await clock.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(context.browserState.owningSpaceId(forTab: tab.id), destination.id)
    }

    func testRulesF2FirstMatchWinsAndLaterMatchIsExplainable() async throws {
        let file = try rulesFile("""
        - url: "*.ryla.ai"
          space: "First"
        - title: "Dashboard*"
          space: "Second"
        """)
        defer { try? FileManager.default.removeItem(at: file) }
        let reply = await client.callTool("rules_explain", ["url": "https://app.ryla.ai", "title": "Dashboard home"])
        let object = try JSONSerialization.jsonObject(with: Data(reply.text.utf8)) as? [String: Any]
        let matches = try XCTUnwrap(object?["matches"] as? [[String: Any]])
        XCTAssertEqual(matches.compactMap { $0["space"] as? String }, ["First", "Second"])
        XCTAssertEqual(matches.compactMap { $0["line"] as? Int }, [1, 3])
        XCTAssertEqual(matches.compactMap { $0["selected"] as? Bool }, [true, false])
        XCTAssertTrue(control.janisRules.matches(url: "https://app.ryla.ai.example.com", title: "").isEmpty)
    }

    func testRulesAcceptancePlacesRYLATabInAppFolderUsingBatch() async throws {
        let client = try AgentTestClient(path: socketURL)
        _ = await client.initialize(name: "Codex")
        let manager = try XCTUnwrap(context.spaceManager)
        let destination = try manager.createSpace(name: "RYLA", profileId: space.profileId)
        let folder = await client.callTool("folder_create", ["spaceId": destination.id.uuidString, "name": "App"])
        XCTAssertFalse(folder.isError, folder.text)
        let file = try rulesFile("""
        - url: "*.ryla.ai"
          space: "RYLA"
          folder: "App"
        """)
        defer { try? FileManager.default.removeItem(at: file) }
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        let tab = try XCTUnwrap(window.createTabStateFirst(url: URL(string: "https://app.ryla.ai"), activate: false))
        while context.browserState.owningSpaceId(forTab: tab.id) != destination.id, clock.now < deadline {
            try await clock.sleep(for: .milliseconds(20))
        }
        let target = try XCTUnwrap(context.browserState.space(id: destination.id)?.spaceTab)
        let app = try XCTUnwrap(context.browserState.structuralProjection(forSpace: destination.id)?.folders.first)
        XCTAssertTrue(target.tabIds(inFolder: app.id).contains(tab.id))
    }

    func testRuleRecreatesItsFolderAfterTheFolderWentWithItsLastTab() async throws {
        let manager = try XCTUnwrap(context.spaceManager)
        let destination = try manager.createSpace(name: "Code", profileId: space.profileId)
        let file = try rulesFile("""
        - url: "*github.com"
          space: "Code"
          folder: "GitHub"
        """)
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertTrue(context.browserState.structuralProjection(forSpace: destination.id)?.folders.isEmpty ?? true)
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        let tab = try XCTUnwrap(window.createTabStateFirst(url: URL(string: "https://github.com/lilo"), activate: false))
        while context.browserState.owningSpaceId(forTab: tab.id) != destination.id, clock.now < deadline {
            try await clock.sleep(for: .milliseconds(20))
        }
        let folders = try XCTUnwrap(context.browserState.structuralProjection(forSpace: destination.id)?.folders)
        XCTAssertEqual(folders.map(\.name), ["GitHub"])
        let target = try XCTUnwrap(context.browserState.space(id: destination.id)?.spaceTab)
        XCTAssertTrue(target.tabIds(inFolder: try XCTUnwrap(folders.first).id).contains(tab.id))
    }

    private func rulesFile(_ body: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "lilo-rules-\(UUID()).yaml")
        try body.write(to: url, atomically: true, encoding: .utf8)
        control.janisRulesFileOverride = url
        addTeardownBlock { JanisRules.placements = [] }
        return url
    }

    private func structureBatchID(_ text: String) throws -> String {
        let result = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: String]
        return try XCTUnwrap(result?["batchId"])
    }

    func testTabsArchiveRejectsMissingTabAndPublishesCommittedArchive() async throws {
        let client = try AgentTestClient(path: socketURL)
        _ = await client.initialize(name: "Codex")
        let tab = try XCTUnwrap(window.createTabStateFirst(url: URL(string: "about:blank#archive"), activate: false))
        let number = control.number(for: tab.id)
        let rejected = await client.callTool("tabs_archive", ["tabIds": [number, Int.max]])
        XCTAssertTrue(rejected.isError)
        XCTAssertFalse(context.tabArchive.entries.contains { $0.url == tab.url })
        let archived = await client.callTool("tabs_archive", ["tabIds": [number]])
        XCTAssertFalse(archived.isError, archived.text)
        XCTAssertTrue(context.tabArchive.entries.contains { $0.url == tab.url })
        XCTAssertNotEqual(context.browserState.durableTab(for: tab.id)?.1.isClosed, false)
    }

    func testArchiveUndoRestoresEntryDisplacedByTheSpaceLimit() async throws {
        let client = try AgentTestClient(path: socketURL)
        _ = await client.initialize(name: "Codex")
        for index in 0..<TabArchive.maxPerSpace {
            let url = try XCTUnwrap(URL(string: "about:blank#archive-limit-\(index)"))
            context.tabArchive.add(.init(spaceId: space.id, url: url, title: "Existing"))
        }
        let oldest = try XCTUnwrap(context.tabArchive.entries.first)
        let tab = try XCTUnwrap(window.createTabStateFirst(url: URL(string: "about:blank#new-archive"), activate: false))
        let archived = await client.callTool("tabs_archive", ["tabIds": [control.number(for: tab.id)]])
        XCTAssertFalse(archived.isError, archived.text)
        XCTAssertFalse(context.tabArchive.entries.contains(oldest))
        let undone = await client.callTool("batch_undo", ["batchId": try structureBatchID(archived.text)])
        XCTAssertFalse(undone.isError, undone.text)
        XCTAssertTrue(context.tabArchive.entries.contains(oldest))
        XCTAssertEqual(context.tabArchive.entries.count, TabArchive.maxPerSpace)
    }

    func testArchiveWriteFailureReportsPendingAndCanBeReplayed() async throws {
        let client = try AgentTestClient(path: socketURL)
        _ = await client.initialize(name: "Codex")
        let path = URL(fileURLWithPath: context.appSupportDirectory).appendingPathComponent("ArchivedTabs.json")
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: path) }
        let tab = try XCTUnwrap(window.createTabStateFirst(url: URL(string: "about:blank#pending"), activate: false))
        let archived = await client.callTool("tabs_archive", ["tabIds": [control.number(for: tab.id)]])
        XCTAssertFalse(archived.isError, archived.text)
        let result = try JSONSerialization.jsonObject(with: Data(archived.text.utf8)) as? [String: String]
        XCTAssertEqual(result?["archivePending"], "true")
        XCTAssertFalse(context.tabArchive.entries.contains { $0.url == tab.url })
        try FileManager.default.removeItem(at: path)
        XCTAssertTrue(context.deliverJanisArchives(profileId: space.profileId))
        XCTAssertTrue(context.tabArchive.entries.contains { $0.url == tab.url })
    }

    func testTabsDedupeIgnoresFragmentsAndPreservesPinnedTabs() async throws {
        let client = try AgentTestClient(path: socketURL)
        _ = await client.initialize(name: "Codex")
        let manager = try XCTUnwrap(context.spaceManager)
        let fixture = try manager.createSpace(name: "Dedupe fixture", profileId: space.profileId)
        context.browserState.storeSpace(id: fixture.id, snapshot: window.restoredSpaceSnapshot(for: fixture))
        // Keep all three source URLs intact while testing structure, without WebKit navigating about: URLs.
        let older = try XCTUnwrap(window.createTabStateFirst(url: URL(string: "https://example.test/dedupe#older"), inSpace: fixture.id))
        let pinned = try XCTUnwrap(window.createTabStateFirst(url: URL(string: "https://example.test/dedupe#pinned"), inSpace: fixture.id))
        _ = try window.applyBrowserCommand(.setPinned(spaceId: fixture.id, tabId: pinned.id, isPinned: true))
        let newest = try XCTUnwrap(window.createTabStateFirst(url: URL(string: "https://example.test/dedupe#newest"), inSpace: fixture.id))
        _ = try window.applyBrowserCommand(.activateTab(spaceId: fixture.id, tabId: newest.id))
        let reply = await client.callTool("tabs_dedupe", ["spaceId": fixture.id.uuidString])
        XCTAssertFalse(reply.isError, reply.text)
        let result = try JSONSerialization.jsonObject(with: Data(reply.text.utf8)) as? [String: String]
        XCTAssertEqual(result?["closed"], "1")
        XCTAssertNotEqual(context.browserState.durableTab(for: older.id)?.1.isClosed, false)
        XCTAssertEqual(context.browserState.durableTab(for: pinned.id)?.1.isClosed, false)
        XCTAssertEqual(context.browserState.durableTab(for: newest.id)?.1.isClosed, false)
    }

    // janis: Agents open the same local report again and again: the older copy closes, the one on screen stays.
    func testTabsDedupeClosesAnOlderReportCopyButNeverTheOneOnScreen() async throws {
        let client = try AgentTestClient(path: socketURL)
        _ = await client.initialize(name: "Codex")
        let fixture = try XCTUnwrap(context.spaceManager).createSpace(name: "Report fixture", profileId: space.profileId)
        context.browserState.storeSpace(id: fixture.id, snapshot: window.restoredSpaceSnapshot(for: fixture))
        let report = URL(fileURLWithPath: "/tmp/lilo-dedupe-report.html")
        let older = try XCTUnwrap(window.createTabStateFirst(url: report, inSpace: fixture.id))
        let shown = try XCTUnwrap(window.createTabStateFirst(url: report, inSpace: fixture.id))
        let newest = try XCTUnwrap(window.createTabStateFirst(url: report, inSpace: fixture.id))
        _ = try window.applyBrowserCommand(.activateTab(spaceId: fixture.id, tabId: newest.id))
        context.browserState.displayedTabIds.insert(shown.id)
        defer { context.browserState.displayedTabIds.remove(shown.id) }

        let reply = await client.callTool("tabs_dedupe", ["spaceId": fixture.id.uuidString])

        XCTAssertFalse(reply.isError, reply.text)
        let result = try JSONSerialization.jsonObject(with: Data(reply.text.utf8)) as? [String: String]
        XCTAssertEqual(result?["closed"], "1")
        XCTAssertNotEqual(context.browserState.durableTab(for: older.id)?.1.isClosed, false)
        XCTAssertEqual(context.browserState.durableTab(for: shown.id)?.1.isClosed, false)
        XCTAssertEqual(context.browserState.durableTab(for: newest.id)?.1.isClosed, false)
    }
}
