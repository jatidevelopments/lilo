import Foundation

extension AgentControl {
    @MainActor
    private final class StructurePlan {
        let staged = BrowserStateStore()
        var profileId: UUID?
        var publications: [() -> Void] = []
        var archives: [TabArchive.Entry] = []
        var touched: Set<UUID> = []
        var result: [String: String] = [:]
        var previous: [UUID: SpaceTabState] = [:]
        var checks: [() -> Bool] = []

        func include(_ space: Space, from live: BrowserStateStore) throws {
            guard !space.isPrivate, profileId == nil || profileId == space.profileId else {
                throw AgentToolError("Choose tabs from one persistent profile.".localized, code: "conflict")
            }
            profileId = space.profileId
            if staged.space(id: space.id) == nil {
                guard let snapshot = live.space(id: space.id) else {
                    throw AgentToolError("Destination Space is unavailable".localized, code: "not_found")
                }
                previous[space.id] = snapshot.spaceTab.state
                staged.storeSpace(id: space.id, snapshot: .init(spaceTab: snapshot.spaceTab, engines: [:]))
            }
        }
    }

    func janisStructure(_ name: String, _ arguments: [String: Any], session: AgentSession) async throws -> [String: String] {
        let steps: [[String: Any]]
        if name == "structure_batch" {
            guard let supplied = arguments["steps"] as? [[String: Any]], !supplied.isEmpty else {
                throw AgentToolError("Supply at least one structure step.".localized, code: "unsupported")
            }
            steps = supplied
        } else {
            steps = [["name": name, "input": arguments]]
        }
        guard let context, let coordinator = context.sessionPersistenceCoordinator,
              let commander = context.windows.activeWindow else {
            throw AgentToolError("Open a Lilo window.".localized, code: "needs_user")
        }
        let plan = StructurePlan()
        let wholeBrowser = janisWholeBrowser(session)
        let authorizedFolders = Set(session.folders.values)
        for step in steps {
            guard let operation = step["name"] as? String, let input = step["input"] as? [String: Any] else {
                throw AgentToolError("Invalid structure step.".localized, code: "unsupported")
            }
            switch operation {
            case "tabs_move":
                try janisPlanMove(input, session: session, plan: plan, commander: commander)
            case "folder_create", "folder_rename", "folder_delete":
                try janisPlanFolder(operation, input, session: session, plan: plan, commander: commander)
            case "tabs_close", "tabs_archive":
                try janisPlanClose(input, session: session, plan: plan, commander: commander, archive: operation == "tabs_archive")
            case "tabs_dedupe":
                try janisPlanDedupe(input, session: session, plan: plan, commander: commander)
            default:
                throw AgentToolError("Invalid structure step.".localized, code: "unsupported")
            }
        }
        let states = plan.staged.persistableSpaceTabStates().filter {
            name == "structure_batch" || plan.touched.contains($0.spaceId)
        }
        guard !states.isEmpty, let profileId = plan.profileId else { return plan.result }
        let expected = try coordinator.structureRevisions(for: Set(states.map(\.spaceId)), inProfile: profileId)
        let batchId = UUID()
        do {
            try await coordinator.persistStructureBatch(
                id: batchId, owner: session.id.uuidString, expected: expected, inProfile: profileId,
                previous: plan.previous,
                prepare: {
                    guard !self.janisStopped, !session.janisStopped, !session.connection.isClosed else {
                        throw AgentToolError("Agent actions are stopped", code: "needs_user")
                    }
                    guard wholeBrowser == self.janisWholeBrowser(session), authorizedFolders == Set(session.folders.values),
                          plan.checks.allSatisfy({ $0() }) else { throw Self.janisStructureConflict }
                    return states
                },
                archives: { plan.archives },
                publish: {
                    if !plan.archives.isEmpty { context.deliverJanisArchives(profileId: profileId) }
                    for publish in plan.publications { publish() }
                }
            )
        } catch SessionPersistenceCoordinator.StructureReservationError.busy {
            throw AgentToolError("The sidebar is busy".localized, code: "busy", nextStep: "Retry after the sidebar drag ends.".localized)
        } catch SessionPersistenceCoordinator.StructureReservationError.staleSpace,
                SessionPersistenceCoordinator.StructureReservationError.unavailableSpace,
                SpaceTabStateStore.StructureWriteError.staleSpace {
            throw Self.janisStructureConflict
        }
        guard states.allSatisfy({ entry in
            context.browserState.spaceTabState(forSpace: entry.spaceId)?.tree == entry.state.tree
        }) else {
            throw AgentToolError("The browser could not complete the action", code: "unclear_outcome",
                                 nextStep: "Load the current tab list.".localized)
        }
        plan.result["batchId"] = batchId.uuidString
        return plan.result
    }

    func janisUndoBatch(_ arguments: [String: Any], session: AgentSession) async throws -> [String: String] {
        guard let context, let manager = context.spaceManager, let dbManager = context.dbManager,
              let coordinator = context.sessionPersistenceCoordinator, let commander = context.windows.activeWindow else {
            throw AgentToolError("Open a Lilo window.".localized, code: "needs_user")
        }
        guard let rawId = arguments["batchId"] as? String, let id = UUID(uuidString: rawId) else {
            throw Self.janisStructureConflict
        }
        let visible = janisVisibleSpaces(session).map { $0.0 }.filter { !$0.isPrivate }
        let owner = session.id.uuidString
        do {
            for profileId in Set(visible.map(\.profileId)) {
                let store = try SpaceTabStateStore(dbPool: dbManager.pool(for: profileId))
                guard let record = try store.undoRecord(id: id, owner: owner) else { continue }
                let spaceIds = Set(record.states.map(\.spaceId))
                guard spaceIds.isSubset(of: Set(visible.map(\.id))) else { throw Self.janisStructureConflict }
                let expected = try coordinator.structureRevisions(for: spaceIds, inProfile: profileId)
                let batchId = UUID()
                let previous = Dictionary(uniqueKeysWithValues: record.states.compactMap { entry in
                    context.browserState.spaceTabState(forSpace: entry.spaceId).map { (entry.spaceId, $0) }
                })
                var restored: [(spaceId: UUID, state: SpaceTabState)] = []
                try await coordinator.persistStructureBatch(
                    id: batchId, owner: owner, expected: expected, inProfile: profileId,
                    previous: previous, undo: record,
                    prepare: {
                        guard !self.janisStopped, !session.janisStopped, !session.connection.isClosed else {
                            throw AgentToolError("Agent actions are stopped", code: "needs_user")
                        }
                        guard spaceIds.isSubset(of: Set(self.janisVisibleSpaces(session).map { $0.0.id })) else {
                            throw Self.janisStructureConflict
                        }
                        restored = try record.states.map { entry in
                            guard var current = context.browserState.spaceTabState(forSpace: entry.spaceId) else {
                                throw Self.janisStructureConflict
                            }
                            current.tree = try Self.janisUndoTree(before: entry.before.tree, after: entry.after.tree, current: current.tree)
                            let original = SpaceTab(spaceId: entry.spaceId, state: entry.before)
                            for tabId in original.index.tabIds {
                                if let owner = context.browserState.owningSpaceId(forTab: tabId), !spaceIds.contains(owner),
                                   SpaceTab(spaceId: entry.spaceId, state: current).index.tabIds.contains(tabId) {
                                    throw Self.janisStructureConflict
                                }
                            }
                            if current.activeTabId == entry.after.activeTabId {
                                current.activeTabId = entry.before.activeTabId
                                current.activationHistory = entry.before.activationHistory
                            }
                            return (entry.spaceId, SpaceTabStateRepair.repaired(current))
                        }
                        return restored
                    },
                    publish: {
                        if !record.archiveIds.isEmpty { context.deliverJanisArchives(profileId: profileId) }
                        for entry in restored {
                            guard let destination = manager.space(with: entry.spaceId) else { continue }
                            for tabId in SpaceTab(spaceId: entry.spaceId, state: entry.state).index.tabIds {
                                guard let sourceId = context.browserState.owningSpaceId(forTab: tabId), sourceId != entry.spaceId,
                                      let source = manager.space(with: sourceId) else { continue }
                                Self.janisPublishMove(tabId: tabId, from: source, to: destination, context: context,
                                                      commander: commander, coordinator: coordinator, manager: manager)
                            }
                        }
                        let changes = context.browserState.restoreJanisStructures(restored)
                        guard let first = changes.first else { return }
                        let change = BrowserChangeSet(spaceId: first.spaceId, stateChanges: changes)
                        commander.browserRuntimeCoordinator.applyRuntimeProjection(from: change)
                        commander.emitBrowserChangeToAllWindows(change)
                        context.agentControl.refreshControlledTabs()
                    }
                )
                return ["batchId": batchId.uuidString]
            }
        } catch SessionPersistenceCoordinator.StructureReservationError.busy {
            throw AgentToolError("The sidebar is busy".localized, code: "busy", nextStep: "Retry after the sidebar drag ends.".localized)
        } catch SessionPersistenceCoordinator.StructureReservationError.staleSpace,
                SessionPersistenceCoordinator.StructureReservationError.unavailableSpace,
                SpaceTabStateStore.StructureWriteError.staleSpace,
                SpaceTabStateStore.StructureWriteError.undoConflict {
            throw Self.janisStructureConflict
        }
        throw Self.janisStructureConflict
    }

    private static func janisUndoTree(before: StoredSidebarTree, after: StoredSidebarTree,
                                      current: StoredSidebarTree) throws -> StoredSidebarTree {
        try StoredSidebarTree(
            pinned: janisUndoNodes(before.pinned, after.pinned, current.pinned),
            unpinned: janisUndoNodes(before.unpinned, after.unpinned, current.unpinned),
            bookmarked: janisUndoNodes(before.bookmarked, after.bookmarked, current.bookmarked)
        )
    }

    private static func janisUndoNodes(_ before: [StoredSidebarNode], _ after: [StoredSidebarNode],
                                       _ current: [StoredSidebarNode]) throws -> [StoredSidebarNode] {
        if before == after { return current }
        let beforeIds = before.map(\.id)
        let afterIds = after.map(\.id)
        let currentIds = current.map(\.id)
        let beforeById = Dictionary(uniqueKeysWithValues: before.map { ($0.id, $0) })
        let afterById = Dictionary(uniqueKeysWithValues: after.map { ($0.id, $0) })
        let currentById = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })
        let restoresOrder = beforeIds != afterIds
        if restoresOrder {
            guard currentIds == afterIds else { throw janisStructureConflict }
            for node in current where beforeById[node.id] == nil {
                guard node == afterById[node.id] else { throw janisStructureConflict }
            }
        }
        let changed = after.filter { beforeById[$0.id] != $0 }
        if changed.contains(where: { currentById[$0.id] == nil }) { throw janisStructureConflict }
        return try (restoresOrder ? before : current).map { node in
            guard let prior = beforeById[node.id] else { return node }
            guard let saved = afterById[node.id], var live = currentById[node.id] else { return prior }
            if case let .folder(oldFolder) = prior, case var .folder(newFolder) = saved, case var .folder(liveFolder) = live {
                var oldFolder = oldFolder
                let children = try janisUndoNodes(oldFolder.children, newFolder.children, liveFolder.children)
                let isUnlocked = liveFolder.isUnlocked
                oldFolder.children = []
                newFolder.children = []
                liveFolder.children = []
                oldFolder.isUnlocked = false
                newFolder.isUnlocked = false
                liveFolder.isUnlocked = false
                if oldFolder != newFolder {
                    guard newFolder == liveFolder else { throw janisStructureConflict }
                    liveFolder = oldFolder
                }
                liveFolder.isUnlocked = isUnlocked
                liveFolder.children = children
                return .folder(liveFolder)
            }
            if prior != saved || (restoresOrder && beforeIds.firstIndex(of: node.id) != afterIds.firstIndex(of: node.id)) {
                guard live == saved else { throw janisStructureConflict }
                live = prior
            }
            return live
        }
    }

    static var janisStructureConflict: AgentToolError {
        AgentToolError("The tab list changed".localized, code: "conflict", nextStep: "Load the current tab list.".localized)
    }

    private func janisStagedTarget(_ number: Int, session: AgentSession, plan: StructurePlan) -> (Space, Tab, Bool)? {
        guard let (source, tab, owned) = janisTarget(number, session: session) else { return nil }
        guard plan.staged.space(id: source.id) != nil else { return (source, tab, owned) }
        guard let (spaceId, moved) = plan.staged.durableTab(for: tab.id), !moved.isClosed,
              let destination = context?.spaceManager?.space(with: spaceId) else { return nil }
        return (destination, moved, owned)
    }

    private func janisPlanMove(_ arguments: [String: Any], session: AgentSession, plan: StructurePlan,
                               commander: MainWindowController) throws {
        guard let context, let manager = context.spaceManager, let coordinator = context.sessionPersistenceCoordinator else {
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
            guard let (source, tab, _) = janisStagedTarget(number, session: session, plan: plan) else { throw janisMissingTabs(session) }
            guard !source.isPrivate, source.profileId == destination.profileId else {
                throw AgentToolError("Tabs can only move within their profile".localized, code: "conflict",
                                     nextStep: "Choose a destination in the same profile.".localized)
            }
            return (source, tab)
        }
        try plan.include(destination, from: context.browserState)
        for (source, _) in targets { try plan.include(source, from: context.browserState) }
        let staged = plan.staged
        plan.touched.formUnion(targets.map { $0.0.id })
        plan.touched.insert(spaceId)
        var placements: [BrowserCommand] = []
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
        plan.publications.append {
            for ((source, tab), placement) in zip(targets, placements) {
                if source.id != spaceId {
                    Self.janisPublishMove(tabId: tab.id, from: source, to: destination, context: context,
                                          commander: commander, coordinator: coordinator, manager: manager)
                }
                let host = context.windows.windows(showing: spaceId).first ?? commander
                _ = try? host.applyBrowserCommand(placement, structureCommitted: true)
            }
        }
    }

    private static func janisPublishMove(tabId: UUID, from source: Space, to destination: Space,
                                         context: BrowserContext, commander: MainWindowController,
                                         coordinator: SessionPersistenceCoordinator, manager: SpaceManager) {
        let spaceId = destination.id
        if let host = context.windows.windows(showing: source.id).first {
            try? host.moveReservedItem(.tab, id: tabId, from: source, to: destination,
                                      coordinator: coordinator, spaceManager: manager, committed: true)
        } else if let snapshot = context.browserState.space(id: source.id) {
            let change = try? context.browserState.mutate(.moveTabToSpace(
                tabId: tabId, sourceSpaceId: source.id, targetSpaceId: spaceId, allowsPinnedTabs: true
            ))
            context.browserState.transferTabRuntime(
                tabId: tabId, sourceSpaceId: source.id, targetSpaceId: spaceId,
                engine: snapshot.engines[tabId], interactionState: snapshot.interactionStates[tabId],
                restoringStartedAt: snapshot.restoringTabIds[tabId], tabAdapter: snapshot.tabAdapters[tabId]
            )
            if let change {
                commander.browserRuntimeCoordinator.applyRuntimeProjection(from: change)
                commander.emitBrowserChangeToAllWindows(change)
            }
        }
    }

    private func janisMissingTabs(_ session: AgentSession) -> AgentToolError {
        let ids = janisVisibleSpaces(session).flatMap { $0.1 }.prefix(8).map { String(number(for: $0.id)) }
        return AgentToolError("Tab is unavailable".localized + " [" + ids.joined(separator: ", ") + "]",
                              code: "not_found", nextStep: "Load the current tab list.".localized)
    }

    private func janisPlanFolder(_ name: String, _ arguments: [String: Any], session: AgentSession, plan: StructurePlan,
                                 commander: MainWindowController) throws {
        guard let context else { throw AgentToolError("Open a Lilo window.".localized, code: "needs_user") }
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
        try plan.include(space, from: context.browserState)
        guard let spaceTab = plan.staged.space(id: spaceId)?.spaceTab else { throw Self.janisStructureConflict }
        let command = try Self.janisFolderCommand(name, title: title, folderId: folderId, spaceTab: spaceTab)
        try plan.staged.mutate(command)
        plan.touched.insert(spaceId)
        plan.publications.append {
            let host = context.windows.windows(showing: spaceId).first ?? commander
            _ = try? host.applyBrowserCommand(command, structureCommitted: true)
        }
        plan.result["folderId"] = folderId.uuidString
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

    private func janisPlanDedupe(_ arguments: [String: Any], session: AgentSession, plan: StructurePlan,
                                 commander: MainWindowController) throws {
        guard let context, let rawId = arguments["spaceId"] as? String, let spaceId = UUID(uuidString: rawId),
              let (space, _) = janisVisibleSpaces(session).first(where: { $0.0.id == spaceId && !$0.0.isPrivate }),
              let snapshot = context.browserState.space(id: spaceId) else {
            throw AgentToolError("Destination Space is unavailable".localized, code: "not_found")
        }
        let persistedStates = context.windows.activeWindow?.loadPersistedInteractionStates(for: space) ?? [:]
        let liveHost = context.browserState.liveHost(for: spaceId)
        let visibleIds = Set(janisVisibleSpaces(session).flatMap { $0.1 }.map(\.id))
        try plan.include(space, from: context.browserState)
        let stagedTabs = plan.staged.structuralProjection(forSpace: spaceId)?.tabs ?? []
        let projected = stagedTabs.filter { visibleIds.contains($0.id) && !$0.isClosed }
            .map { context.browserState.runtimeOverlay.applied(to: $0) }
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
                    && plan.staged.space(id: spaceId)?.spaceTab.protectingFolder(of: tab.id) == nil
            }
        }
        plan.result["closed"] = String(duplicates.count)
        guard !duplicates.isEmpty else { return }
        try janisPlanClose(["tabIds": duplicates.map { number(for: $0.id) }], session: session, plan: plan,
                           commander: commander, dedupe: true)
    }

    private func janisPlanClose(_ arguments: [String: Any], session: AgentSession, plan: StructurePlan,
                                commander: MainWindowController, dedupe: Bool = false, archive: Bool = false) throws {
        guard let context else { throw AgentToolError("Open a Lilo window.".localized, code: "needs_user") }
        guard let numbers = arguments["tabIds"] as? [Int], !numbers.isEmpty, Set(numbers).count == numbers.count else {
            throw AgentToolError("Supply unique tab IDs.".localized, code: "unsupported")
        }
        let targets = try numbers.map { number -> (Space, Tab) in
            guard let (space, tab, _) = janisStagedTarget(number, session: session, plan: plan) else { throw janisMissingTabs(session) }
            return (space, tab)
        }
        guard let profileId = targets.first?.0.profileId,
              targets.allSatisfy({ !$0.0.isPrivate && $0.0.profileId == profileId }) else {
            throw AgentToolError("Choose tabs from one persistent profile.".localized, code: "conflict")
        }
        for (space, _) in targets { try plan.include(space, from: context.browserState) }
        let staged = plan.staged
        plan.touched.formUnion(targets.map { $0.0.id })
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
                plan.archives.append(.init(spaceId: space.id, url: url, title: tab.title))
            }
            try staged.mutate(.closeTab(spaceId: space.id, tabId: tab.id))
        }
        if dedupe || archive {
            plan.checks.append {
                targets.allSatisfy { _, tab in
                    guard let (liveSpace, liveTab) = context.browserState.durableTab(for: tab.id) else { return false }
                    let engine = context.browserState.liveEngine(forTab: tab.id)
                    if archive {
                        return !context.isBusy(context.browserState.runtimeOverlay.applied(to: liveTab), engine: engine)
                    }
                    return !context.browserState.displayedTabIds.contains(tab.id)
                        && context.browserState.space(id: liveSpace)?.interactionStates[tab.id] == nil
                        && engine?.isFormDirty != true
                }
            }
        }
        plan.publications.append {
            for (space, tab) in targets {
                if let host = context.windows.windows(showing: space.id).first {
                    host.closeTabStateFirst(id: tab.id, undoable: false, askingPage: false, structureCommitted: true)
                } else {
                    context.browserState.discardParkedEngines([tab.id], spaceId: space.id) { context.discardEngine($0) }
                    _ = try? commander.applyBrowserCommand(.closeTab(spaceId: space.id, tabId: tab.id), structureCommitted: true)
                }
            }
        }
    }
}
