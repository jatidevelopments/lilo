import XCTest
import WebKit
@testable import Lilo

@MainActor
final class AgentFoldersTests: AgentToolTestCase {
    private func tabId(of number: Int) throws -> UUID {
        try XCTUnwrap(control.tabNumbers.first { $0.value == number }?.key)
    }

    private func folderName(of client: AgentTestClient) async throws -> String {
        let reply = await client.callTool("tabs_context_mcp")
        let object = try JSONSerialization.jsonObject(with: Data(reply.text.utf8)) as? [String: Any]
        let id = try XCTUnwrap((object?["tabGroupId"] as? String).flatMap(UUID.init(uuidString:)), reply.text)
        let folders = context.spaceManager?.spaces.flatMap {
            context.browserState.structuralProjection(forSpace: $0.id)?.folders ?? []
        } ?? []
        return try XCTUnwrap(folders.first { $0.id == id }?.name)
    }

    func testEachConversationGetsItsOwnFolder() async throws {
        let first = try AgentTestClient(path: socketURL)
        _ = await first.initialize(name: "Codex")
        let second = try AgentTestClient(path: socketURL)
        _ = await second.initialize(name: "Codex")
        _ = await first.callTool("tabs_create_mcp")
        _ = await second.callTool("tabs_create_mcp")

        let firstTabs = try await availableTabs(first)
        let secondTabs = try await availableTabs(second)

        XCTAssertEqual(firstTabs.count, 1)
        XCTAssertEqual(secondTabs.count, 1)
        XCTAssertNotEqual(firstTabs.first?["tabId"] as? Int, secondTabs.first?["tabId"] as? Int, "neither sees the other's tabs")
    }

    func testTabsStayTheAgentsWhileNoWindowIsOpen() async throws {
        let tab = try await newAgentTab()
        let engine = try engine(forTab: tab)

        context.windows.remove(window)
        control.refreshControlledTabs()
        context.windows.add(window)

        XCTAssertTrue(engine.isAgentControlled)
        XCTAssertNotNil(control.captures[try XCTUnwrap(control.tabNumbers.first { $0.value == tab }?.key)])
    }

    func testFolderIsNamedAfterTheTask() async throws {
        _ = await client.callTool("tabs_create_mcp", ["title": "Signup flow"])

        let name = try await folderName(of: client)

        XCTAssertEqual(name, "Signup flow")
    }

    func testEachTaskOfOneConnectionGetsItsOwnFolder() async throws {
        // An agent app's chats share one lilo-mcp: each names its own task.
        let signup = await client.callTool("tabs_create_mcp", ["title": "Signup flow"])
        let export = await client.callTool("tabs_create_mcp", ["title": "CSV export bug"])
        let signupTab = try XCTUnwrap(signup.text.split(separator: " ").last.flatMap { Int($0) }, signup.text)
        let exportTab = try XCTUnwrap(export.text.split(separator: " ").last.flatMap { Int($0) }, export.text)

        let listed = await client.callTool("tabs_context_mcp", ["title": "Signup flow"])
        let object = try JSONSerialization.jsonObject(with: Data(listed.text.utf8)) as? [String: Any]
        let folders = try XCTUnwrap(context.browserState.structuralProjection(forSpace: XCTUnwrap(agentsSpaceId))?.folders)

        XCTAssertEqual(Set(folders.map(\.name)), ["Signup flow", "CSV export bug"])
        XCTAssertEqual((object?["availableTabs"] as? [[String: Any]])?.map { $0["tabId"] as? Int }, [signupTab])
        let navigated = await client.callTool("navigate", ["tabId": exportTab, "url": "about:blank"])
        XCTAssertFalse(navigated.isError, "a tab of the other task stays reachable: \(navigated.text)")
    }

    func testFolderIsNamedAfterTheProjectWithoutATitle() async throws {
        let agent = try AgentTestClient(path: socketURL)
        agent.roots = ["file:///Users/me/Projects/lilo"]
        _ = await agent.initialize(name: "claude-code")
        _ = await agent.callTool("tabs_create_mcp")

        let name = try await folderName(of: agent)

        XCTAssertEqual(name, "Claude Code - lilo")
    }

    func testFolderNameFallsBackToTheClientAndTime() async throws {
        let agent = try AgentTestClient(path: socketURL)
        _ = await agent.initialize(name: "claude-code")
        _ = await agent.callTool("tabs_create_mcp")

        let name = try await folderName(of: agent)

        XCTAssertTrue(name.hasPrefix("Claude Code - "), name)
    }

    func testAgentsSpaceStartsCleanEachRun() async throws {
        _ = try await newAgentTab()
        client.close()
        control.setEnabled(false)
        let relaunched = AgentControl(context: context, socketURL: socketURL)
        relaunched.setEnabled(true)
        defer { relaunched.setEnabled(false) }
        let agent = try AgentTestClient(path: socketURL)
        _ = await agent.initialize()

        _ = await agent.callTool("tabs_create_mcp")

        let session = try XCTUnwrap(relaunched.sessions.first { $0.clientName == "Test Agent" })
        let folders = context.browserState.structuralProjection(forSpace: try XCTUnwrap(session.isolatedSpaceId))?.folders ?? []
        XCTAssertEqual(folders.count, 1, "the replacement connection starts with one folder")
    }


    func testNewConnectionsDoNotCleanAnotherConnectionsFolders() async throws {
        let own = try await newAgentTab()
        let ownSpace = try XCTUnwrap(agentsSpaceId)
        let other = try AgentTestClient(path: socketURL)
        defer { other.close() }
        _ = await other.initialize(name: "Codex")
        _ = await other.callTool("tabs_create_mcp")
        XCTAssertTrue(isOpen(try tabId(of: own), in: ownSpace))
        let theirSession = try XCTUnwrap(control.sessions.first { $0.clientName == "Codex" })
        XCTAssertNotEqual(theirSession.isolatedSpaceId, ownSpace)
    }


    func testResetDropsOnlyTheCallersDisposableSpace() async throws {
        let number = try await newAgentTab()
        let own = try XCTUnwrap(agentsSpaceId)
        let other = try AgentTestClient(path: socketURL)
        defer { other.close() }
        _ = await other.initialize(name: "Codex")
        let created = await other.callTool("tabs_create_mcp")
        let otherNumber = try XCTUnwrap(created.text.split(separator: " ").last.flatMap { Int($0) })
        let otherSpace = try XCTUnwrap(control.sessions.first { $0.clientName == "Codex" }?.isolatedSpaceId)

        let reset = await client.callTool("reset_profile")
        XCTAssertFalse(reset.isError, reset.text)
        XCTAssertNil(context.spaceManager?.space(with: own))
        XCTAssertFalse(isOpen(try tabId(of: number), in: own))
        XCTAssertTrue(isOpen(try tabId(of: otherNumber), in: otherSpace))
        XCTAssertNotNil(context.spaceManager?.space(with: space.id))
    }


    func testIdleResetDoesNotWaitForAnActiveConnection() async throws {
        let other = try AgentTestClient(path: socketURL)
        defer { other.close() }
        _ = await other.initialize(name: "Codex")
        _ = await other.callTool("tabs_create_mcp")
        let reset = await client.callTool("reset_profile")
        XCTAssertFalse(reset.isError, reset.text)
        let tabs = try await availableTabs(other)
        XCTAssertEqual(tabs.count, 1)
    }


    func testResetWithLegacyWaitParameterCompletesWithOtherTabsOpen() async throws {
        let other = try AgentTestClient(path: socketURL)
        defer { other.close() }
        _ = await other.initialize(name: "Codex")
        _ = await other.callTool("tabs_create_mcp")
        let reset = await client.callTool("reset_profile", ["wait": 10])
        XCTAssertFalse(reset.isError, reset.text)
        let tabs = try await availableTabs(other)
        XCTAssertEqual(tabs.count, 1)
    }

    func testAnAgentWhoseFolderTheUserDeletedDoesNotHoldTheProfile() async throws {
        let other = try AgentTestClient(path: socketURL)
        _ = await other.initialize(name: "Codex")
        _ = await other.callTool("tabs_create_mcp")
        let spaceId = try XCTUnwrap(control.sessions.first { $0.clientName == "Codex" }?.isolatedSpaceId)
        for folder in context.browserState.structuralProjection(forSpace: spaceId)?.folders ?? [] {
            _ = try window.applyBrowserCommand(.deleteFolderWithTabs(spaceId: spaceId, folderId: folder.id))
        }

        let reset = await client.callTool("reset_profile")

        XCTAssertFalse(reset.isError, reset.text)
    }

    func testTheFirstAgentOfARunClosesBlankTabsLeftInTheAgentsSpace() async throws {
        let spaceId = try control.agentSpace(in: control.agentsProfileId()).space.id
        let blank = Tab(spaceId: spaceId)
        _ = try window.applyBrowserCommand(.createTab(spaceId: spaceId, tab: blank, activate: false))
        control.cleanedAgentsSpaceIds = []

        _ = try control.agentSpace(in: control.agentsProfileId())

        XCTAssertFalse(isOpen(blank.id, in: spaceId))
    }

    func testLegacyCleanupPreservesUserFolders() throws {
        let profile = try control.agentsProfileId()
        let legacy = try control.agentSpace(in: profile).space
        let past = TabFolder(spaceId: legacy.id, name: "Past", isAgentOwned: true)
        let user = TabFolder(spaceId: legacy.id, name: "User")
        _ = try window.applyBrowserCommand(.createFolder(spaceId: legacy.id, folder: past, section: .unpinned))
        _ = try window.applyBrowserCommand(.createFolder(spaceId: legacy.id, folder: user, section: .unpinned))
        control.cleanedAgentsSpaceIds = []

        _ = try control.agentSpace(in: profile)

        let remaining = context.browserState.structuralProjection(forSpace: legacy.id)?.folders.map(\.id)
        XCTAssertEqual(remaining, [user.id])
    }

    func testAnIdleAgentDoesNotHoldTheProfile() async throws {
        let other = try AgentTestClient(path: socketURL)
        _ = await other.initialize(name: "Codex")

        let reset = await client.callTool("reset_profile")

        XCTAssertFalse(reset.isError, reset.text)
    }

    func testResetRefusedInAUserProfile() async throws {
        _ = try await newAgentTab()
        await switchToUserProfile()

        let reply = await client.callTool("reset_profile")

        XCTAssertTrue(reply.isError)
        XCTAssertEqual(reply.meta["lilo/errorCode"] as? String, "unsupported")
    }

    func testTabsCreatedInBackground() async throws {
        let activeBefore = window.tabManager.activeTabId

        let number = try await newAgentTab()

        XCTAssertEqual(window.tabManager.activeTabId, activeBefore, "the user's tab stays the shown one")
        XCTAssertTrue(try engine(forTab: number).isAgentControlled)
        XCTAssertTrue(try engine(forTab: number).view.window === control.parkingWindow, "rendering off screen, in no window of the user's")
        XCTAssertEqual(control.parkingWindow.title, "Agent Tabs".localized, "VoiceOver names the window")
    }

    func testClosedTabReportsNotFound() async throws {
        let number = try await newAgentTab()
        _ = try window.applyBrowserCommand(.closeTab(spaceId: try XCTUnwrap(agentsSpaceId), tabId: try tabId(of: number)))

        let reply = await client.callTool("navigate", ["tabId": number, "url": "about:blank"])

        XCTAssertTrue(reply.isError)
        XCTAssertEqual(reply.meta["lilo/errorCode"] as? String, "not_found")
    }

    func testHandedTabJoinsFolder() async throws {
        await switchToUserProfile()
        _ = try await newAgentTab()
        let agentsSpace = try XCTUnwrap(agentsSpaceId)
        let folderId = try XCTUnwrap(control.agentFolder(for: XCTUnwrap(control.sessions.first), create: false).folderId)
        let userTab = try XCTUnwrap(window.createTabStateFirst(url: URL(string: "about:blank"), activate: false))
        _ = try window.applyBrowserCommand(.moveTabToSpace(tabId: userTab.id, sourceSpaceId: space.id, targetSpaceId: agentsSpace, allowsPinnedTabs: false))
        _ = try window.applyBrowserCommand(.moveSidebarItem(
            spaceId: agentsSpace, kind: .tab, itemId: userTab.id, parentFolderId: folderId, section: .unpinned, insert: .index(1)
        ))

        let tabs = try await availableTabs()

        XCTAssertEqual(tabs.count, 2, "a tab moved into the agent's folder is handed to it")
    }

    func testNavigateLoadsLocalDevServerOverHTTP() async throws {
        let number = try await newAgentTab()

        _ = await client.callTool("navigate", ["tabId": number, "url": "localhost:9"])

        XCTAssertEqual(try engine(forTab: number).currentURL?.scheme, "http")
    }

    func testReleaseOfAHiddenAgentSpaceClearsAgentState() async throws {
        let number = try await newAgentTab()
        let engine = try engine(forTab: number)
        let other = try context.spaceManager!.createSpace(name: "Other", profileId: space.profileId)
        window.switchToSpace(other.id)

        client.close()
        await pollUntil(timeout: 5) { self.control.sessions.isEmpty }

        XCTAssertFalse(engine.isAgentControlled)
        XCTAssertNil(engine.agentDialogHandler, "the user's own use of the tab gets its dialogs back")
    }

    func testReleasedViewStopsRenderingUnderTheShownTab() async throws {
        let number = try await newAgentTab()
        let engine = try engine(forTab: number)
        XCTAssertNotNil(engine.view.superview)

        client.close()
        await pollUntil(timeout: 5) { !engine.isAgentControlled }

        XCTAssertFalse(engine.isAgentControlled, "a folder nobody drives goes back to normal lifecycle")
        XCTAssertNil(engine.view.superview)
    }

    func testTabMovedOutOfFolderIsNoLongerVisibleAndShowsItsOwnDialogs() async throws {
        let number = try await newAgentTab()
        let engine = try engine(forTab: number)
        _ = try window.applyBrowserCommand(.moveSidebarItem(
            spaceId: try XCTUnwrap(agentsSpaceId), kind: .tab, itemId: try tabId(of: number), parentFolderId: nil, section: .unpinned, insert: .index(0)
        ))

        XCTAssertNil(engine.agentDialogHandler)
        XCTAssertFalse(engine.isAgentControlled)
        let tabs = try await availableTabs()
        XCTAssertTrue(tabs.isEmpty)
    }

    func testAFolderTheUserMovesToTheirSpaceFillsTheWindowAgainWithoutAnAgentCall() async throws {
        await switchToUserProfile()
        let number = try await newAgentTab()
        let engine = try engine(forTab: number)
        let agentsSpace = try XCTUnwrap(context.browserState.owningSpaceId(forTab: tabId(of: number)))
        let folderId = try XCTUnwrap(control.agentFolder(for: XCTUnwrap(control.sessions.first), create: false).folderId)
        window.switchToSpace(agentsSpace)

        try window.moveToSpace(.folder, id: folderId, targetSpaceId: space.id)
        XCTAssertTrue(engine === (try self.engine(forTab: number)), "the page moves with its engine within its profile")
        window.switchToSpace(space.id)
        window.activateTabStateFirst(id: try tabId(of: number))

        XCTAssertFalse(engine.isAgentControlled)
        XCTAssertNil(engine.agentViewport)
        XCTAssertEqual(engine.view.frame, window.contentContainerView.bounds, "the page keeps the agent's viewport and runs past the window")
        XCTAssertEqual(engine.view.layer?.cornerRadius, 0, "the window frame rounds a page that fills it")
    }

    func testAgentLeavesAViewShownInAnotherWindowWhereItIs() async throws {
        let number = try await newAgentTab()
        let engine = try engine(forTab: number)
        let other = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 400, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
        other.contentView?.addSubview(engine.view)

        _ = await client.callTool("read_page", ["tabId": number])

        XCTAssertTrue(engine.view.window === other)
    }

    func testAConversationsAgentNeverDrivesTheConversationsOwnTab() async throws {
        let folder = TabFolder(spaceId: space.id, name: "Conversation", color: "#795ceb")
        let agentTab = Tab(title: "Conversation", spaceId: space.id, kind: .agent, cwd: NSTemporaryDirectory(), agentId: "test-agent")
        _ = try window.applyBrowserCommand(.createFolder(spaceId: space.id, folder: folder, section: .unpinned))
        _ = try window.applyBrowserCommand(.createTab(spaceId: space.id, tab: agentTab, activate: false))
        _ = try window.applyBrowserCommand(.moveSidebarItem(
            spaceId: space.id, kind: .tab, itemId: agentTab.id, parentFolderId: folder.id, section: .unpinned, insert: .index(0)
        ))
        let session = try XCTUnwrap(control.sessions.first)
        session.conversationSpaceId = space.id
        session.conversationTabId = agentTab.id
        session.folders[nil] = folder.id
        let conversationNumber = control.number(for: agentTab.id)

        let reply = await client.callTool("tabs_context_mcp", ["createIfEmpty": true])

        XCTAssertFalse(reply.isError, reply.text)
        let listed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(reply.text.utf8)) as? [String: Any])
        let numbers = (listed["availableTabs"] as? [[String: Any]] ?? []).compactMap { $0["tabId"] as? Int }
        XCTAssertEqual(numbers.count, 1)
        XCTAssertFalse(numbers.contains(conversationNumber), "the conversation is not one of its pages")
        let pages = control.tabs(inFolder: folder.id, spaceId: space.id).filter { $0.kind == .web }
        XCTAssertEqual(pages.count, 1, "a page of its own opens under the conversation")
        let navigate = await client.callTool("navigate", ["tabId": conversationNumber, "url": "about:blank"])
        XCTAssertTrue(navigate.isError, "the conversation's tab never loads a page")
    }

    func testAConversationsAgentOpensItsTabsWhereTheConversationMoved() async throws {
        let first = TabFolder(spaceId: space.id, name: "Before", color: "#795ceb")
        let moved = TabFolder(spaceId: space.id, name: "After", color: "#795ceb")
        let agentTab = Tab(title: "Conversation", spaceId: space.id, kind: .agent, cwd: NSTemporaryDirectory(), agentId: "test-agent")
        _ = try window.applyBrowserCommand(.createFolder(spaceId: space.id, folder: first, section: .unpinned))
        _ = try window.applyBrowserCommand(.createFolder(spaceId: space.id, folder: moved, section: .unpinned))
        _ = try window.applyBrowserCommand(.createTab(spaceId: space.id, tab: agentTab, activate: false))
        _ = try window.applyBrowserCommand(.moveSidebarItem(
            spaceId: space.id, kind: .tab, itemId: agentTab.id, parentFolderId: moved.id, section: .unpinned, insert: .index(0)
        ))
        let session = try XCTUnwrap(control.sessions.first)
        session.conversationSpaceId = space.id
        session.conversationTabId = agentTab.id
        session.folders[nil] = first.id

        let number = try await newAgentTab()

        let tabId = try tabId(of: number)
        XCTAssertEqual(context.browserState.durableTab(for: tabId)?.tab.groupId, moved.id, "the page goes where the conversation is now")
    }

    func testAFoldedFolderUnfoldsForItsFirstPageOnly() throws {
        let folder = TabFolder(spaceId: space.id, name: "Conversation", color: "#795ceb", isCollapsed: true)
        _ = try window.applyBrowserCommand(.createFolder(spaceId: space.id, folder: folder, section: .unpinned))
        let isCollapsed = { self.context.browserState.structuralProjection(forSpace: self.space.id)?.folders.first { $0.id == folder.id }?.isCollapsed }

        _ = try control.createTab(inFolder: folder.id, space: space, host: window)
        XCTAssertEqual(isCollapsed(), false, "the first page shows under the folder")

        _ = try window.applyBrowserCommand(.setFolderCollapsed(spaceId: space.id, folderId: folder.id, isCollapsed: true))
        _ = try control.createTab(inFolder: folder.id, space: space, host: window)
        XCTAssertEqual(isCollapsed(), true, "a folder the user folded again stays folded")
    }

    func testNewTabsAndPopupsFromAnAgentTabStayInItsFolderInTheBackground() async throws {
        let number = try await agentTab(showing: """
            <!doctype html><body style="margin:0">
            <a href="about:blank#tab" target="_blank" style="position:absolute;left:20px;top:20px;width:200px;height:40px;display:block">Tab</a>
            <button style="position:absolute;left:20px;top:100px;width:200px;height:40px" onclick="window.open('about:blank#popup', 'p', 'width=300,height=200')">Popup</button>
            </body>
            """)
        let activeBefore = window.tabManager.activeTabId

        _ = await client.callTool("computer", ["tabId": number, "action": "left_click", "coordinate": [120, 40]])
        _ = await client.callTool("computer", ["tabId": number, "action": "left_click", "coordinate": [120, 120]])
        // Both opened once the folder holds them: a wrong placement would have happened by then too.
        let opened = await pollUntil(timeout: 10) { (try? await self.availableTabs().count) == 3 }

        XCTAssertTrue(opened, "the link and the popup open as tabs of the agent's folder")
        XCTAssertEqual(window.tabManager.activeTabId, activeBefore, "the user's tab stays the shown one")
        XCTAssertTrue(window.pagePopups.isEmpty, "no popup window opens over the user's")
    }

    func testAWindowAnAgentTabOpensKeepsItsOpener() async throws {
        let number = try await agentTab(showing: """
            <!doctype html><body style="margin:0">
            <button style="position:absolute;left:20px;top:20px;width:200px;height:40px" onclick="window.popup = window.open('', 'p')">Open</button>
            </body>
            """)

        _ = await client.callTool("computer", ["tabId": number, "action": "left_click", "coordinate": [120, 40]])
        let opened = await pollUntil(timeout: 10) { (try? await self.availableTabs().count) == 2 }

        XCTAssertTrue(opened, "the window opens as a tab of the agent's folder")
        let hasPopup = try await js("window.popup !== null && !window.popup.closed", tab: number) as? Bool
        XCTAssertEqual(hasPopup, true, "the page keeps a handle on the window it opened")
    }

    func testAgentTabCannotPullItsWindowForward() async throws {
        let number = try await newAgentTab()
        let activeBefore = window.tabManager.activeTabId

        window.tabRequestsForeground(try engine(forTab: number))

        XCTAssertEqual(window.tabManager.activeTabId, activeBefore)
    }

    func testAParkedTabSleepsWhileTheAgentThinksAndWakesForItsNextCall() async throws {
        let sleepDelay = AgentControl.sleepDelay
        AgentControl.sleepDelay = 0.2
        defer { AgentControl.sleepDelay = sleepDelay }
        let number = try await agentTab(showing: "<title>Idle</title>")
        let id = try XCTUnwrap(control.tabNumbers.first { $0.value == number }?.key)
        let engine = try XCTUnwrap(context.browserState.liveEngine(forTab: id))

        let slept = await pollUntil(timeout: 5) { (try? await engine.wkWebView.evaluateJavaScript("document.visibilityState")) as? String == "hidden" }
        let visibility = await client.callTool("javascript_tool", ["tabId": number, "action": "javascript_exec", "text": "document.visibilityState"])
        let animating = await client.callTool("javascript_tool", [
            "tabId": number, "action": "javascript_exec", "text": "await new Promise(r => requestAnimationFrame(() => r(true)))"
        ])

        XCTAssertTrue(slept, "nobody sees a parked tab the agent left alone")
        XCTAssertEqual(visibility.text, "\"visible\"", "awake before the tool reads the page")
        XCTAssertEqual(animating.text, "true")
    }

    func testAProfiledTabNeverSleeps() async throws {
        let sleepDelay = AgentControl.sleepDelay
        AgentControl.sleepDelay = 0.2
        defer { AgentControl.sleepDelay = sleepDelay }
        let number = try await agentTab(showing: "<title>Profiled</title>")
        let id = try XCTUnwrap(control.tabNumbers.first { $0.value == number }?.key)
        let engine = try XCTUnwrap(context.browserState.liveEngine(forTab: id))
        control.profilingTabIds.insert(id)

        _ = await client.callTool("get_page_text", ["tabId": number])
        try await Task.sleep(for: .seconds(0.6))

        let visibility = try await engine.wkWebView.evaluateJavaScript("document.visibilityState") as? String
        XCTAssertEqual(visibility, "visible", "a profile spans the calls between its start and its stop")
    }

    func testAgentWorksAtFullRateWhileTheUserStaysInTheirSpace() async throws {
        let number = try await agentTab(showing: "<title>Kept</title><button onclick='clicks++'>B</button><script>window.clicks = 0</script>")

        let text = await client.callTool("get_page_text", ["tabId": number])
        let visibility = await client.callTool("javascript_tool", ["tabId": number, "action": "javascript_exec", "text": "document.visibilityState"])
        let animating = await client.callTool("javascript_tool", [
            "tabId": number, "action": "javascript_exec", "text": "await new Promise(r => requestAnimationFrame(() => r(true)))"
        ])

        XCTAssertEqual(window.tabManager.currentSpaceId, space.id, "the user never left their space")
        XCTAssertTrue(text.text.contains("Kept"), text.text)
        XCTAssertEqual(visibility.text, "\"visible\"", "not throttled as a hidden page")
        XCTAssertEqual(animating.text, "true", "animation frames still run")
    }

    func testATabUnderTheShownTabRunsAtFullRate() async throws {
        let number = try await newAgentTab()
        window.switchToSpace(try XCTUnwrap(agentsSpaceId))

        let visibility = await client.callTool("javascript_tool", ["tabId": number, "action": "javascript_exec", "text": "document.visibilityState"])

        XCTAssertTrue(try engine(forTab: number).view.superview === window.contentContainerView)
        XCTAssertEqual(visibility.text, "\"visible\"", "an occluded window must not throttle what the agent measures")
    }

    func testTabTheUserPicksInTheAgentsSpaceShowsAboveTheOthers() async throws {
        let first = try tabId(of: try await newAgentTab())
        let second = try tabId(of: try await newAgentTab())
        window.switchToSpace(try XCTUnwrap(agentsSpaceId))
        window.activateTabStateFirst(id: first)
        window.activateTabStateFirst(id: second)

        window.activateTabStateFirst(id: first)

        let shown = try XCTUnwrap(window.tabManager.engineTab(for: first)).view
        XCTAssertTrue(window.contentContainerView.subviews.last === shown, "the other agent tab stays rendered, under it")
    }

    func testABridgeThatReconnectsStartsWithNoDisposableTabs() async throws {
        AgentControl.reconnectGrace = .seconds(10)
        let number = try await newAgentTab()
        _ = await client.callTool("resize_window", ["tabId": number, "width": 500, "height": 400])
        client.close()
        await pollUntil(timeout: 5) { self.control.sessions.first?.connection.isClosed == true }

        let again = try AgentTestClient(path: socketURL)
        defer { again.close() }
        _ = await again.initialize(name: "Test Agent")

        let reply = await again.callTool("tabs_context_mcp")
        XCTAssertTrue(reply.text.contains("No tab group exists yet"), reply.text)
        let closed = await again.callTool("get_page_text", ["tabId": number])
        XCTAssertEqual(closed.meta["lilo/errorCode"] as? String, "not_found")
        XCTAssertEqual(control.sessions.count, 1, "the dropped session gave way to the new one")
    }

    func testAnAgentRelaunchedThroughANewLauncherStartsWithNoDisposableTabs() async throws {
        AgentControl.reconnectGrace = .seconds(10)
        let number = try await newAgentTab()
        let dropped = try XCTUnwrap(control.sessions.first)
        XCTAssertFalse(dropped.identity.isEmpty, "the test client is signed")
        // Claude Desktop starts lilo-mcp through a `disclaimer` launcher: a new one, with a new pid, each time.
        dropped.clientPID = 99_999
        client.close()
        await pollUntil(timeout: 5) { dropped.connection.isClosed }

        let again = try AgentTestClient(path: socketURL)
        defer { again.close() }
        _ = await again.initialize(name: "Test Agent")

        let reply = await again.callTool("tabs_context_mcp")
        XCTAssertTrue(reply.text.contains("No tab group exists yet"), reply.text)
        let closed = await again.callTool("get_page_text", ["tabId": number])
        XCTAssertEqual(closed.meta["lilo/errorCode"] as? String, "not_found")
        XCTAssertEqual(control.sessions.count, 1, "the dropped session gave way to the new one")
    }

    func testAnotherLiveConversationOfTheSameAgentKeepsToItsOwnTabs() async throws {
        AgentControl.reconnectGrace = .seconds(10)
        _ = try await newAgentTab()
        let first = try XCTUnwrap(control.sessions.first)
        // Another Claude Code conversation: the same signed app, in a process of its own that still runs.
        first.clientPID = 1
        client.close()
        await pollUntil(timeout: 5) { first.connection.isClosed }

        let other = try AgentTestClient(path: socketURL)
        defer { other.close() }
        _ = await other.initialize(name: "Test Agent")

        let context = await other.callTool("tabs_context_mcp", [:])
        XCTAssertTrue(context.text.contains("No tab group exists yet"), context.text)
    }

    func testAgentConnectingAgainBeforeItsOldConnectionClosesStartsWithNoDisposableTabs() async throws {
        AgentControl.reconnectGrace = .seconds(10)
        let number = try await newAgentTab()
        let again = try AgentTestClient(path: socketURL)
        defer { again.close() }
        _ = await again.initialize(name: "Test Agent")

        client.close()
        await pollUntil(timeout: 5) { self.control.sessions.count == 1 }

        let reply = await again.callTool("tabs_context_mcp")
        XCTAssertTrue(reply.text.contains("No tab group exists yet"), reply.text)
        let closed = await again.callTool("get_page_text", ["tabId": number])
        XCTAssertEqual(closed.meta["lilo/errorCode"] as? String, "not_found")
    }

    func testTabClosedWithItsConversationSaysWhy() async throws {
        let number = try await newAgentTab()
        client.close()
        await pollUntil(timeout: 5) { self.control.sessions.isEmpty }
        let again = try AgentTestClient(path: socketURL)
        defer { again.close() }
        _ = await again.initialize(name: "Test Agent")

        let reply = await again.callTool("navigate", ["tabId": number, "url": "about:blank"])

        XCTAssertTrue(reply.isError)
        XCTAssertEqual(reply.meta["lilo/errorCode"] as? String, "not_found")
    }

    func testTwoAgentsWorkInDifferentProfilesAtOnce() async throws {
        let mine = try await agentTab(showing: "<title>Mine</title>")
        let other = try AgentTestClient(path: socketURL)
        _ = await other.initialize(name: "Codex")
        await switchToUserProfile(other)
        let created = await other.callTool("tabs_create_mcp")
        let theirs = try XCTUnwrap(created.text.split(separator: " ").last.flatMap { Int($0) })

        let mineSpace = try XCTUnwrap(context.browserState.owningSpaceId(forTab: try tabId(of: mine)).flatMap(context.spaceManager!.space(with:)))
        let theirSpace = try XCTUnwrap(context.browserState.owningSpaceId(forTab: try tabId(of: theirs)).flatMap(context.spaceManager!.space(with:)))
        XCTAssertEqual(mineSpace.profileId, try control.agentsProfileId())
        XCTAssertEqual(theirSpace.profileId, space.profileId)
        XCTAssertNotEqual(theirSpace.id, space.id, "never in the user's own space")
        XCTAssertTrue(mineSpace.isPrivate)
        XCTAssertTrue(context.settingsStore!.agentsSpaceIds.contains(theirSpace.id))
        let text = await client.callTool("get_page_text", ["tabId": mine])
        XCTAssertFalse(text.isError, "the other agent's switch left this one alone: \(text.text)")
        XCTAssertTrue(text.text.contains("Mine"), text.text)
    }


    func testSwitchingProfileLeavesBothDisposableTabsInPlace() async throws {
        let mine = try await agentTab(showing: "<title>Mine</title>")
        let oldSpace = try XCTUnwrap(agentsSpaceId)
        let other = try AgentTestClient(path: socketURL)
        defer { other.close() }
        _ = await other.initialize(name: "Codex")
        let created = await other.callTool("tabs_create_mcp")
        let theirs = try XCTUnwrap(created.text.split(separator: " ").last.flatMap { Int($0) })
        let theirEngine = try engine(forTab: theirs)

        let reply = await switchToUserProfile()

        XCTAssertFalse(reply.isError, reply.text)
        XCTAssertEqual(context.browserState.owningSpaceId(forTab: try tabId(of: mine)), oldSpace)
        XCTAssertTrue(try engine(forTab: theirs) === theirEngine)
        let new = try await newAgentTab()
        let newSpace = try XCTUnwrap(context.browserState.owningSpaceId(forTab: tabId(of: new)))
        XCTAssertEqual(context.spaceManager?.space(with: newSpace)?.profileId, space.profileId)
    }

    func testDeletingAProfileSendsItsAgentsBackToTheAgentsProfile() async throws {
        await switchToUserProfile()
        let number = try await newAgentTab()
        let userAgentsSpace = try XCTUnwrap(context.browserState.owningSpaceId(forTab: try tabId(of: number)))

        try control.returnAgents(from: try XCTUnwrap(context.spaceManager!.space(with: userAgentsSpace)))

        XCTAssertNil(context.spaceManager!.space(with: userAgentsSpace))
        XCTAssertNotEqual(context.browserState.owningSpaceId(forTab: try tabId(of: number)), userAgentsSpace)
        let list = await client.callTool("list_profiles")
        let profiles = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(list.text.utf8)) as? [[String: Any]])
        XCTAssertEqual(profiles.first { $0["current"] as? Bool == true }?["ephemeral"] as? Bool, true)
    }

    func testReadingDiscardedTabWaitsForItsReplacementDocument() async throws {
        let tab = try await agentTab(showing: "<button>Read after wake</button>")
        let id = try tabId(of: tab)
        let owner = try XCTUnwrap(context.browserState.owningSpaceId(forTab: id))
        XCTAssertTrue(context.windows.windows(showing: owner).isEmpty)
        let first = await client.callTool("read_page", ["tabId": tab])
        let range = try XCTUnwrap(first.text.range(of: #"ref_[0-9]+"#, options: .regularExpression))
        let oldRef = String(first.text[range])
        let previous = try engine(forTab: tab)
        context.browserState.discardParkedEngines([id], spaceId: owner) { context.discardEngine($0) }
        XCTAssertNil(context.browserState.liveEngine(forTab: id))

        let reply = await client.callTool("read_page", ["tabId": tab])
        XCTAssertFalse(reply.isError, reply.text)
        XCTAssertTrue(reply.text.contains("Read after wake"))
        XCTAssertFalse(try engine(forTab: tab) === previous)
        let stale = await client.callTool("read_page", ["tabId": tab, "ref_id": oldRef])
        XCTAssertEqual(stale.meta["lilo/errorCode"] as? String, "conflict")
    }

    func testATabWhoseEngineWasReplacedStaysTheAgents() async throws {
        let number = try await newAgentTab()
        let id = try tabId(of: number)
        window.switchToSpace(try XCTUnwrap(agentsSpaceId))
        window.tabManager.discardEngines([id])

        _ = await client.callTool("navigate", ["tabId": number, "url": "data:text/html,<p>back</p>"])

        XCTAssertTrue(try engine(forTab: number).isAgentControlled, "the new engine keeps the agent's lifecycle and dialogs")
    }

    func testAgentsWorkInTheirOwnSpaceAndEphemeralProfile() async throws {
        let id = try tabId(of: try await newAgentTab())

        let agentsSpace = try XCTUnwrap(context.spaceManager!.space(with: agentsSpaceId))
        XCTAssertEqual(context.browserState.owningSpaceId(forTab: id), agentsSpace.id)
        XCTAssertNotEqual(agentsSpace.id, space.id, "never in the user's space")
        XCTAssertEqual(agentsSpace.profileId, try control.agentsProfileId())
        XCTAssertNotEqual(agentsSpace.profileId, space.profileId, "none of the user's sign-ins by default")
    }

    func testListProfilesSaysWhichTheAgentsAndTheUserUse() async throws {
        _ = try await newAgentTab()

        let reply = await client.callTool("list_profiles")

        let profiles = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(reply.text.utf8)) as? [[String: Any]])
        let agents = try XCTUnwrap(profiles.first { $0["ephemeral"] as? Bool == true })
        let user = try XCTUnwrap(profiles.first { $0["id"] as? String == space.profileId.uuidString })
        XCTAssertEqual(agents["current"] as? Bool, true)
        XCTAssertEqual(user["usedByUser"] as? Bool, true)
        XCTAssertEqual(user["current"] as? Bool, false)
    }

    func testSwitchingToAUserProfileAsksOnceAndSelectsNewTabs() async throws {
        let number = try await agentTab(showing: "<title>Moved</title>")
        let userProfile = try XCTUnwrap(context.profileManager!.profiles.first { $0.id == space.profileId })

        let switching = Task { [client] in await client!.callTool("switch_profile", ["profile": userProfile.name]) }
        await pollUntil(timeout: 5) { !self.control.pendingConsentAnswers.isEmpty }
        control.answerConsent(try XCTUnwrap(control.pendingConsentAnswers.keys.first), granted: true)
        let reply = await switching.value

        XCTAssertFalse(reply.isError, reply.text)
        let original = try XCTUnwrap(context.browserState.owningSpaceId(forTab: tabId(of: number)))
        XCTAssertEqual(context.spaceManager?.space(with: original)?.profileId, try control.agentsProfileId())
        let newTab = try await newAgentTab()
        let selected = try XCTUnwrap(context.browserState.owningSpaceId(forTab: tabId(of: newTab)))
        XCTAssertEqual(context.spaceManager?.space(with: selected)?.profileId, userProfile.id)

        _ = await client.callTool("switch_profile", ["profile": "Agents"])
        let again = await client.callTool("switch_profile", ["profile": userProfile.name])
        XCTAssertFalse(again.isError, again.text)
        XCTAssertTrue(control.pendingConsentAnswers.isEmpty, "asked once per profile")
    }

    func testLastAgentLeavingDropsItsDisposableSpace() async throws {
        _ = try await newAgentTab()
        let id = try XCTUnwrap(agentsSpaceId)
        try await disconnect()
        XCTAssertNil(context.spaceManager?.space(with: id))
    }

    func testTheWipeLeavesAUserProfilesAgentsSpaceAlone() async throws {
        let server = try await TinyHTTPServer(index: "<!doctype html><p>site</p>")
        await switchToUserProfile()
        let number = try await newAgentTab()
        let engine = try engine(forTab: number)
        engine.loadURL(try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/")))
        await pollUntil { !engine.isLoading }
        _ = try await js("localStorage.setItem('mine', 'keep'); 1", tab: number)
        let userStore = context.profileManager!.dataStore(for: space.profileId).backingStore
        let written = await pollUntil { await !userStore.dataRecords(ofTypes: [WKWebsiteDataTypeLocalStorage]).isEmpty }
        XCTAssertTrue(written)
        let userAgentsSpace = try XCTUnwrap(context.browserState.owningSpaceId(forTab: try tabId(of: number)))

        let wiped = await control.wipeAgentsProfile()

        XCTAssertTrue(wiped, "an agent in a user profile does not hold the agents' one")
        XCTAssertNotNil(context.spaceManager!.space(with: userAgentsSpace))
        XCTAssertEqual(context.browserState.owningSpaceId(forTab: try tabId(of: number)), userAgentsSpace)
        let left = await userStore.dataRecords(ofTypes: [WKWebsiteDataTypeLocalStorage])
        XCTAssertFalse(left.isEmpty, "the user's profile is never wiped")
    }

    func testAgentActionsRecordTheTabActedOn() async throws {
        let number = try await newAgentTab()
        let session = try XCTUnwrap(control.sessions.first)

        _ = await client.callTool("get_page_text", ["tabId": number])

        XCTAssertNotNil(session.actedOn[try tabId(of: number)], "the activity dot follows the tab the agent works on")
        XCTAssertEqual(session.activeCalls, 0)
    }

    func testDisposableTabsShareCookiesWithinOneConnectionAndLeaveWithIt() async throws {
        let server = try await TinyHTTPServer(index: "<!doctype html><p>site</p>")
        let url = "127.0.0.1:\(server.port)/"
        let normal = try await newAgentTab()
        _ = await client.callTool("navigate", ["tabId": normal, "url": url])
        _ = await client.callTool("javascript_tool", ["tabId": normal, "action": "javascript_exec", "text": "document.cookie = 'who=agent; max-age=600'"])
        let created = await client.callTool("tabs_create_mcp", ["isolated": true])
        let isolated = try XCTUnwrap(created.text.split(separator: " ").last.flatMap { Int($0) }, created.text)
        _ = await client.callTool("navigate", ["tabId": isolated, "url": url])

        let cookie = await client.callTool("javascript_tool", ["tabId": isolated, "action": "javascript_exec", "text": "document.cookie"])
        let listed = try await availableTabs()
        let isolatedSpace = try XCTUnwrap(context.spaceManager!.spaces.first { $0.isPrivate })
        let isPrivate = try engine(forTab: isolated).isPrivateBrowsing
        client.close()
        await pollUntil(timeout: 5) { self.context.spaceManager!.space(with: isolatedSpace.id) == nil }

        XCTAssertTrue(cookie.text.contains("who=agent"), cookie.text)
        XCTAssertTrue(isPrivate)
        XCTAssertEqual(listed.first { $0["tabId"] as? Int == isolated }?["isolated"] as? Bool, true)
        XCTAssertNil(listed.first { $0["tabId"] as? Int == normal }?["isolated"])
        XCTAssertNil(context.spaceManager!.space(with: isolatedSpace.id), "the private space goes with the agent")
    }

    func testClosingTheLastIsolatedTabKeepsTheConnectionsStore() async throws {
        let first = await client.callTool("tabs_create_mcp", ["isolated": true])
        let second = await client.callTool("tabs_create_mcp", ["isolated": true])
        let tabIds = try [first, second].map { try XCTUnwrap($0.text.split(separator: " ").last.flatMap { Int($0) }, $0.text) }
        for tabId in tabIds { _ = await client.callTool("navigate", ["tabId": tabId, "url": "data:text/html,<p>page</p>"]) }
        let isolatedSpace = try XCTUnwrap(context.spaceManager!.spaces.first { $0.isPrivate })

        _ = await client.callTool("tabs_close_mcp", ["tabId": tabIds[0]])
        let keptWithATab = context.spaceManager!.space(with: isolatedSpace.id) != nil
        let closed = await client.callTool("tabs_close_mcp", ["tabId": tabIds[1]])

        XCTAssertFalse(closed.isError, closed.text)
        XCTAssertTrue(keptWithATab, "the space stays while one of its tabs is open")
        XCTAssertNotNil(context.spaceManager!.space(with: isolatedSpace.id), "the store belongs to the connection")
    }

    func testAgentLeavingGivesSleepBack() async throws {
        _ = try await newAgentTab()
        XCTAssertFalse(context.powerKeeper.state.working.isEmpty, "a tool call holds the Mac awake")

        client.close()
        await pollUntil(timeout: 5) { self.control.sessions.isEmpty }

        XCTAssertTrue(context.powerKeeper.state.working.isEmpty, "not for the quiet limit after the agent left")
    }

    func testAgentsSpaceStaysLastAfterANewSpace() async throws {
        _ = try await newAgentTab()
        let id = try control.agentSpace(in: control.agentsProfileId()).space.id

        _ = try context.spaceManager!.createSpace(name: "Later", profileId: space.profileId)
        let other = try XCTUnwrap(context.spaceManager!.spaces.first { $0.id != id && !$0.isPrivate })
        try context.spaceManager!.moveSpace(id: other.id, toIndex: .max)

        XCTAssertEqual(context.spaceManager!.spaces.last { !$0.isPrivate }?.id, id)
    }

    private func disconnect() async throws {
        client.close()
        await pollUntil(timeout: 5) { self.control.sessions.isEmpty }
    }

    private func isOpen(_ id: UUID, in spaceId: UUID) -> Bool {
        context.browserState.structuralProjection(forSpace: spaceId)?.tabs.contains { $0.id == id && !$0.isClosed } ?? false
    }

    func testAgentLeavingClosesItsTabs() async throws {
        let id = try tabId(of: try await newAgentTab())
        let spaceId = try XCTUnwrap(agentsSpaceId)

        try await disconnect()

        XCTAssertFalse(isOpen(id, in: spaceId))
        XCTAssertNil(context.browserState.engine(tabId: id, spaceId: spaceId))
        XCTAssertTrue(context.browserState.structuralProjection(forSpace: spaceId)?.folders.isEmpty ?? true)
    }

    func testAgentLeavingDropsDisposableTabsEvenWhenShown() async throws {
        let id = try tabId(of: try await newAgentTab())
        let spaceId = try XCTUnwrap(agentsSpaceId)
        window.switchToSpace(spaceId)

        try await disconnect()

        XCTAssertFalse(isOpen(id, in: spaceId))
    }

    func testClosingTheLastAgentTabLeavesTheAgentsSpace() async throws {
        let id = try tabId(of: try await newAgentTab())
        let spaceId = try XCTUnwrap(agentsSpaceId)
        window.switchToSpace(spaceId)

        window.closeTabStateFirst(id: id, undoable: false)

        XCTAssertFalse(isOpen(id, in: spaceId))
        XCTAssertFalse(context.browserState.structuralProjection(forSpace: spaceId)?.tabs.contains { !$0.isClosed } ?? false, "no blank tab left behind")
        XCTAssertNotEqual(window.tabManager.currentSpaceId, spaceId)
        XCTAssertNotNil(context.spaceManager!.space(with: spaceId), "the connection still owns its store")
    }

    func testFaviconLoadedWhileTheSpaceIsHiddenShowsOnceTheWindowShowsIt() async throws {
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFBQIAX8jx0gAAAABJRU5ErkJggg=="))
        let server = try await TinyHTTPServer { request in
            request.hasPrefix("GET /icon.png ")
                ? ("200 OK", ["Content-Type: image/png"], png)
                : ("200 OK", ["Content-Type: text/html"], Data(#"<!doctype html><link rel="icon" href="/icon.png"><p>page</p>"#.utf8))
        }
        let tab = try await newAgentTab()
        let id = try tabId(of: tab)
        let spaceId = try XCTUnwrap(agentsSpaceId)
        // The chrome already got the space's tabs once: its later full states of it leave out the favicons it holds.
        window.switchToSpace(spaceId)
        window.switchToSpace(space.id)

        _ = await client.callTool("navigate", ["tabId": tab, "url": "http://localhost:\(server.port)/"])
        let loaded = await pollUntil { self.context.browserState.durableTab(for: id)?.tab.faviconDataURL != nil }
        XCTAssertTrue(loaded)
        let recorder = BridgeEventRecorder(window.bridgeRouter)
        window.switchToSpace(spaceId)

        let sent = await pollUntil { recorder.events.contains { $0.name == "browserStateChanged" } }
        XCTAssertTrue(sent)
        let states = recorder.events.filter { $0.name == "browserStateChanged" }.flatMap { $0.data["states"] as? [[String: Any]] ?? [] }
        let shipped = states.first { $0["spaceId"] as? String == spaceId.uuidString }?["tabs"] as? [[String: Any]]
        let favicon = shipped?.first { $0["id"] as? String == id.uuidString }?["faviconDataURL"] as? String
        XCTAssertEqual(favicon, context.browserState.durableTab(for: id)?.tab.faviconDataURL)
    }
}
