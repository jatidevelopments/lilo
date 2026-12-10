import Foundation

extension AgentControl {
    func janisMoveTabs(_ arguments: [String: Any], session: AgentSession) async throws -> [String: String] {
        guard let context, let manager = context.spaceManager, let coordinator = context.sessionPersistenceCoordinator,
              let commander = context.windows.activeWindow else {
            throw AgentToolError("Open a Lilo window.".localized, code: "needs_user")
        }
        let visible = janisVisibleSpaces(session)
        guard let rawSpace = arguments["spaceId"] as? String, let spaceId = UUID(uuidString: rawSpace),
              let destination = visible.first(where: { $0.0.id == spaceId && !$0.0.isPrivate })?.0 else {
            throw AgentToolError("Destination Space is unavailable".localized, code: "not_found")
        }
        guard let numbers = arguments["tabIds"] as? [Int], !numbers.isEmpty, Set(numbers).count == numbers.count else {
            throw AgentToolError("Supply unique tab IDs.".localized, code: "unsupported")
        }
        let folderId = (arguments["folderId"] as? String).flatMap(UUID.init(uuidString:))
        if arguments["folderId"] != nil, folderId == nil {
            throw AgentToolError("Destination folder is unavailable".localized, code: "not_found")
        }
        let targets = try numbers.map { number -> (Space, Tab) in
            guard let (source, tab, _) = janisTarget(number, session: session) else { throw janisMissingTabs(session) }
            guard !source.isPrivate, source.profileId == destination.profileId else {
                throw AgentToolError("Tabs can only move within their profile".localized, code: "conflict",
                                     nextStep: "Choose a destination in the same profile.".localized)
            }
            return (source, tab)
        }
        let spaceIds = Set(targets.map { $0.0.id }).union([spaceId])
        let expected = try coordinator.structureRevisions(for: spaceIds, inProfile: destination.profileId)
        let batchId = UUID()
        var placements: [BrowserCommand] = []
        do {
            try await coordinator.persistStructureBatch(
                id: batchId, owner: session.id.uuidString, expected: expected, inProfile: destination.profileId,
                prepare: {
                    guard !self.janisStopped, !session.janisStopped, !session.connection.isClosed else {
                        throw AgentToolError("Agent actions are stopped", code: "needs_user")
                    }
                    let staged = BrowserStateStore()
                    for id in spaceIds {
                        guard let snapshot = context.browserState.space(id: id) else { throw self.janisMissingTabs(session) }
                        staged.storeSpace(id: id, snapshot: .init(spaceTab: snapshot.spaceTab, engines: [:]))
                    }
                    let destinationTab = staged.space(id: spaceId)?.spaceTab
                    if let folderId {
                        guard let folder = destinationTab?.folder(id: folderId), !folder.isSplit, folder.lock == nil,
                              self.janisWholeBrowser(session) || session.folders.values.contains(folderId) else {
                            throw AgentToolError("Destination folder is unavailable".localized, code: "not_found")
                        }
                    } else if !self.janisWholeBrowser(session) {
                        throw AgentToolError("Destination folder is unavailable".localized, code: "not_found")
                    }
                    for (source, tab) in targets {
                        if source.id != spaceId {
                            try staged.mutate(.moveTabToSpace(tabId: tab.id, sourceSpaceId: source.id, targetSpaceId: spaceId, allowsPinnedTabs: true))
                        }
                        guard let section = folderId.flatMap({ destinationTab?.section(of: $0) })
                                ?? staged.space(id: spaceId)?.spaceTab.section(of: tab.id) else {
                            throw self.janisMissingTabs(session)
                        }
                        let placement = BrowserCommand.moveSidebarItem(
                            spaceId: spaceId, kind: .tab, itemId: tab.id, parentFolderId: folderId, section: section, insert: .index(Int.max)
                        )
                        try staged.mutate(placement)
                        placements.append(placement)
                    }
                    return staged.persistableSpaceTabStates()
                },
                publish: {
                    for ((source, tab), placement) in zip(targets, placements) {
                        if source.id != spaceId {
                            if let host = context.windows.windows(showing: source.id).first {
                                try? host.moveReservedItem(.tab, id: tab.id, from: source, to: destination,
                                                          coordinator: coordinator, spaceManager: manager, committed: true)
                            } else if let snapshot = context.browserState.space(id: source.id) {
                                let change = try? context.browserState.mutate(.moveTabToSpace(
                                    tabId: tab.id, sourceSpaceId: source.id, targetSpaceId: spaceId, allowsPinnedTabs: true
                                ))
                                context.browserState.transferTabRuntime(
                                    tabId: tab.id, sourceSpaceId: source.id, targetSpaceId: spaceId,
                                    engine: snapshot.engines[tab.id], interactionState: snapshot.interactionStates[tab.id],
                                    restoringStartedAt: snapshot.restoringTabIds[tab.id], tabAdapter: snapshot.tabAdapters[tab.id]
                                )
                                if let change {
                                    commander.browserRuntimeCoordinator.applyRuntimeProjection(from: change)
                                    commander.emitBrowserChangeToAllWindows(change)
                                }
                            }
                        }
                        let host = context.windows.windows(showing: spaceId).first ?? commander
                        _ = try? host.applyBrowserCommand(placement, structureCommitted: true)
                    }
                }
            )
        } catch SessionPersistenceCoordinator.StructureReservationError.busy {
            throw AgentToolError("The sidebar is busy".localized, code: "busy", nextStep: "Retry after the sidebar drag ends.".localized)
        } catch SessionPersistenceCoordinator.StructureReservationError.staleSpace,
                SpaceTabStateStore.StructureWriteError.staleSpace {
            if numbers.contains(where: { self.janisTarget($0, session: session) == nil }) { throw janisMissingTabs(session) }
            throw AgentToolError("The tab list changed".localized, code: "conflict", nextStep: "Load the current tab list.".localized)
        }
        guard targets.allSatisfy({ _, tab in
            guard let (owner, moved) = context.browserState.durableTab(for: tab.id) else { return false }
            return owner == spaceId && moved.groupId == folderId
        }) else {
            throw AgentToolError("The browser could not complete the action", code: "unclear_outcome",
                                 nextStep: "Load the current tab list.".localized)
        }
        return ["batchId": batchId.uuidString]
    }

    private func janisMissingTabs(_ session: AgentSession) -> AgentToolError {
        let ids = janisVisibleSpaces(session).flatMap { $0.1 }.prefix(8).map { String(number(for: $0.id)) }
        return AgentToolError("Tab is unavailable".localized + " [" + ids.joined(separator: ", ") + "]",
                              code: "not_found", nextStep: "Load the current tab list.".localized)
    }
}

extension AgentControl {
    func janisFolderChange(_ name: String, _ arguments: [String: Any], session: AgentSession) async throws -> [String: String] {
        guard let context, let coordinator = context.sessionPersistenceCoordinator, let commander = context.windows.activeWindow else {
            throw AgentToolError("Open a Lilo window.".localized, code: "needs_user")
        }
        guard let rawSpace = arguments["spaceId"] as? String, let spaceId = UUID(uuidString: rawSpace),
              let space = janisVisibleSpaces(session).first(where: { $0.0.id == spaceId && !$0.0.isPrivate })?.0,
              janisWholeBrowser(session) else {
            throw AgentToolError("Destination Space is unavailable".localized, code: "not_found")
        }
        let title = (arguments["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if name != "folder_delete", title.isEmpty {
            throw AgentToolError("Enter a folder name.".localized, code: "unsupported")
        }
        let folderId: UUID
        if name == "folder_create" {
            folderId = UUID()
        } else if let rawFolder = arguments["folderId"] as? String, let id = UUID(uuidString: rawFolder) {
            folderId = id
        } else {
            throw AgentToolError("Destination folder is unavailable".localized, code: "not_found")
        }
        let batchId = UUID()
        let expected = try coordinator.structureRevisions(for: [spaceId], inProfile: space.profileId)
        var plannedCommand: BrowserCommand?
        do {
            try await coordinator.persistStructureBatch(
                id: batchId, owner: session.id.uuidString, expected: expected, inProfile: space.profileId,
                prepare: {
                    guard !self.janisStopped, !session.janisStopped, !session.connection.isClosed else {
                        throw AgentToolError("Agent actions are stopped", code: "needs_user")
                    }
                    guard let spaceTab = context.browserState.space(id: spaceId)?.spaceTab else {
                        throw AgentToolError("Destination Space is unavailable".localized, code: "not_found")
                    }
                    let command = try Self.janisFolderCommand(name, title: title, folderId: folderId, spaceTab: spaceTab)
                    let staged = BrowserStateStore()
                    staged.storeSpace(id: spaceId, snapshot: .init(spaceTab: spaceTab, engines: [:]))
                    try staged.mutate(command)
                    plannedCommand = command
                    return staged.persistableSpaceTabStates()
                },
                publish: {
                    if let plannedCommand {
                        let host = context.windows.windows(showing: spaceId).first ?? commander
                        _ = try? host.applyBrowserCommand(plannedCommand, structureCommitted: true)
                    }
                }
            )
        } catch SessionPersistenceCoordinator.StructureReservationError.busy {
            throw AgentToolError("The sidebar is busy".localized, code: "busy", nextStep: "Retry after the sidebar drag ends.".localized)
        } catch SessionPersistenceCoordinator.StructureReservationError.staleSpace,
                SpaceTabStateStore.StructureWriteError.staleSpace {
            throw AgentToolError("The tab list changed".localized, code: "conflict", nextStep: "Load the current tab list.".localized)
        }
        return ["batchId": batchId.uuidString, "folderId": folderId.uuidString]
    }

    private static func janisFolderCommand(_ name: String, title: String, folderId: UUID, spaceTab: SpaceTab) throws -> BrowserCommand {
        let spaceId = spaceTab.spaceId
        if name == "folder_create" {
            return .createFolder(spaceId: spaceId, folder: TabFolder(id: folderId, spaceId: spaceId, name: title), section: .unpinned)
        }
        guard let folder = spaceTab.folder(id: folderId), folder.lock == nil else {
            throw AgentToolError("Destination folder is unavailable".localized, code: "not_found")
        }
        if name == "folder_rename" {
            return .updateFolder(spaceId: spaceId, folderId: folderId, name: title, color: folder.color, isCollapsed: folder.isCollapsed)
        }
        let count = spaceTab.tabIds(inFolder: folderId).count
        guard count == 0 else {
            throw AgentToolError(String(format: "Folder contains %lld tabs.".localized, Int64(count)), code: "conflict",
                                 nextStep: "Move or archive the tabs first.".localized)
        }
        return .deleteFolder(spaceId: spaceId, folderId: folderId)
    }
}

extension AgentControl {
    func janisDedupeTabs(_ arguments: [String: Any], session: AgentSession) async throws -> [String: String] {
        guard let context, let rawId = arguments["spaceId"] as? String, let spaceId = UUID(uuidString: rawId),
              let (space, visible) = janisVisibleSpaces(session).first(where: { $0.0.id == spaceId && !$0.0.isPrivate }),
              let snapshot = context.browserState.space(id: spaceId) else {
            throw AgentToolError("Destination Space is unavailable".localized, code: "not_found")
        }
        let persistedStates = context.windows.activeWindow?.loadPersistedInteractionStates(for: space) ?? [:]
        let liveHost = context.browserState.liveHost(for: spaceId)
        let visibleIds = Set(visible.map(\.id))
        let projected = context.browserState.projectedSidebar(from: snapshot).tabs.filter { visibleIds.contains($0.id) }
        let active = Set(context.windows.windows(showing: spaceId).compactMap { $0.tabManager.activeOpenTabId })
            .union([snapshot.spaceTab.state.activeTabId].compactMap { $0 })
        let candidates = projected.compactMap { tab -> (String, Tab)? in
            guard let url = tab.url, var components = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return nil }
            components.fragment = nil
            return components.string.map { ($0, tab) }
        }
        let duplicates = Dictionary(grouping: candidates, by: { $0.0 }).values.flatMap { group -> [Tab] in
            let ranked = group.map(\.1).sorted { lhs, rhs in
                let left = lhs.lastActiveAt ?? .distantPast
                let right = rhs.lastActiveAt ?? .distantPast
                return left == right ? lhs.id.uuidString < rhs.id.uuidString : left > right
            }
            return ranked.dropFirst().filter { tab in
                !active.contains(tab.id) && !tab.isPinned && !tab.isBookmarked && !tab.hasUnsavedFormData
                    && tab.customTitle == nil && !tab.neverSleep && snapshot.interactionStates[tab.id] == nil
                    && persistedStates[tab.id] == nil && liveHost?.interactionState(for: tab.id) == nil
                    && snapshot.spaceTab.protectingFolder(of: tab.id) == nil
            }
        }
        guard !duplicates.isEmpty else { return ["closed": "0"] }
        return try await janisCloseTabs(["tabIds": duplicates.map { number(for: $0.id) }], session: session, dedupe: true)
    }

    func janisCloseTabs(_ arguments: [String: Any], session: AgentSession, dedupe: Bool = false, archive: Bool = false) async throws -> [String: String] {
        guard let context, let coordinator = context.sessionPersistenceCoordinator, let commander = context.windows.activeWindow else {
            throw AgentToolError("Open a Lilo window.".localized, code: "needs_user")
        }
        guard let numbers = arguments["tabIds"] as? [Int], !numbers.isEmpty, Set(numbers).count == numbers.count else {
            throw AgentToolError("Supply unique tab IDs.".localized, code: "unsupported")
        }
        let targets = try numbers.map { number -> (Space, Tab) in
            guard let (space, tab, _) = janisTarget(number, session: session) else { throw janisMissingTabs(session) }
            return (space, tab)
        }
        guard let profileId = targets.first?.0.profileId,
              targets.allSatisfy({ !$0.0.isPrivate && $0.0.profileId == profileId }) else {
            throw AgentToolError("Choose tabs from one persistent profile.".localized, code: "conflict")
        }
        let spaceIds = Set(targets.map { $0.0.id })
        let expected = try coordinator.structureRevisions(for: spaceIds, inProfile: profileId)
        let batchId = UUID()
        var entries: [TabArchive.Entry] = []
        do {
            try await coordinator.persistStructureBatch(
                id: batchId, owner: session.id.uuidString, expected: expected, inProfile: profileId,
                prepare: {
                    guard !self.janisStopped, !session.janisStopped, !session.connection.isClosed else {
                        throw AgentToolError("Agent actions are stopped", code: "needs_user")
                    }
                    let staged = BrowserStateStore()
                    for id in spaceIds {
                        guard let snapshot = context.browserState.space(id: id) else { throw self.janisMissingTabs(session) }
                        staged.storeSpace(id: id, snapshot: .init(spaceTab: snapshot.spaceTab, engines: [:]))
                    }
                    for (space, tab) in targets {
                        if dedupe, let snapshot = context.browserState.space(id: space.id),
                           context.browserState.displayedTabIds.contains(tab.id) || snapshot.interactionStates[tab.id] != nil
                               || context.browserState.liveEngine(forTab: tab.id)?.isFormDirty == true {
                            throw AgentToolError("The tab list changed".localized, code: "conflict",
                                                 nextStep: "Load the current tab list.".localized)
                        }
                        if archive {
                            guard let url = tab.url, !tab.isClosed, !tab.isPinned, !tab.isBookmarked,
                                  !context.isBusy(tab, engine: context.browserState.liveEngine(forTab: tab.id)) else {
                                throw AgentToolError("The tab list changed".localized, code: "conflict",
                                                     nextStep: "Load the current tab list.".localized)
                            }
                            entries.append(.init(spaceId: space.id, url: url, title: tab.title))
                        }
                        try staged.mutate(.closeTab(spaceId: space.id, tabId: tab.id))
                    }
                    return staged.persistableSpaceTabStates()
                },
                archives: { entries },
                publish: {
                    if archive { context.deliverJanisArchives(profileId: profileId) }
                    for (space, tab) in targets {
                        if let host = context.windows.windows(showing: space.id).first {
                            host.closeTabStateFirst(id: tab.id, undoable: false, askingPage: false, structureCommitted: true)
                        } else {
                            context.browserState.discardParkedEngines([tab.id], spaceId: space.id) { context.discardEngine($0) }
                            _ = try? commander.applyBrowserCommand(.closeTab(spaceId: space.id, tabId: tab.id), structureCommitted: true)
                        }
                    }
                }
            )
        } catch SessionPersistenceCoordinator.StructureReservationError.busy {
            throw AgentToolError("The sidebar is busy".localized, code: "busy", nextStep: "Retry after the sidebar drag ends.".localized)
        } catch SessionPersistenceCoordinator.StructureReservationError.staleSpace,
                SpaceTabStateStore.StructureWriteError.staleSpace {
            if numbers.contains(where: { self.janisTarget($0, session: session) == nil }) { throw janisMissingTabs(session) }
            throw AgentToolError("The tab list changed".localized, code: "conflict", nextStep: "Load the current tab list.".localized)
        }
        return ["batchId": batchId.uuidString]
    }
}
