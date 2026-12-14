import AppKit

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
        var closeChecks: [() throws -> Void] = []
        var closeTargets: [UUID] = []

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
        guard let context, let commander = context.windows.activeWindow else {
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
        return try await janisCommit(plan, session: session, includeAll: name == "structure_batch") {
            wholeBrowser == self.janisWholeBrowser(session) && authorizedFolders == Set(session.folders.values)
        }
    }

    private func janisCommit(_ plan: StructurePlan, session: AgentSession?, includeAll: Bool = false,
                             authorized: () -> Bool) async throws -> [String: String] {
        guard let context, let coordinator = context.sessionPersistenceCoordinator else {
            throw AgentToolError("Open a Lilo window.".localized, code: "needs_user")
        }
        let states = plan.staged.persistableSpaceTabStates().filter {
            includeAll || plan.touched.contains($0.spaceId)
        }
        guard !states.isEmpty, let profileId = plan.profileId else { return plan.result }
        let batchId = UUID()
        do {
            let expected = try coordinator.structureRevisions(for: Set(states.map(\.spaceId)), inProfile: profileId)
            try plan.closeChecks.forEach { try $0() }
            let closeTargets = plan.closeTargets.map { id in
                let engine = context.browserState.liveEngine(forTab: id)
                return (id: id, engine: engine, revision: engine?.closeDocumentRevision)
            }
            for target in closeTargets {
                guard let engine = target.engine else { continue }
                guard await engine.permitsAgentClose() else {
                    throw AgentToolError("Tab has unsaved input.".localized, code: "conflict",
                                         nextStep: "Save the input in Lilo, then retry.".localized)
                }
            }
            var previousAtCommit = plan.previous
            try await coordinator.persistStructureBatch(
                id: batchId, owner: session?.id.uuidString ?? "janis-local", expected: expected, inProfile: profileId,
                previous: { previousAtCommit },
                prepare: {
                    try Task.checkCancellation()
                    if let session, self.janisStopped || session.janisStopped || session.connection.isClosed {
                        throw AgentToolError("Agent actions are stopped", code: "needs_user")
                    }
                    guard authorized(), plan.checks.allSatisfy({ $0() }) else { throw Self.janisStructureConflict }
                    guard closeTargets.allSatisfy({ target in
                        context.browserState.liveEngine(forTab: target.id) === target.engine
                            && target.engine?.closeDocumentRevision == target.revision
                    }) else { throw Self.janisStructureConflict }
                    try plan.closeChecks.forEach { try $0() }
                    let current = Dictionary(uniqueKeysWithValues: states.compactMap { entry in
                        context.browserState.spaceTabState(forSpace: entry.spaceId).map { (entry.spaceId, $0) }
                    })
                    previousAtCommit = current
                    let tabs = Self.janisLiveTabs(current.values)
                    return try states.map { entry in
                        guard let prior = plan.previous[entry.spaceId], var live = current[entry.spaceId] else {
                            throw Self.janisStructureConflict
                        }
                        live.tree = try Self.janisUndoTree(before: entry.state.tree, after: prior.tree,
                                                          current: live.tree, liveTabs: tabs)
                        if live.activeTabId == prior.activeTabId, prior.activeTabId != entry.state.activeTabId {
                            live.activeTabId = entry.state.activeTabId
                        }
                        return (entry.spaceId, SpaceTabStateRepair.repaired(live))
                    }
                },
                archives: { plan.archives },
                displacedArchives: { try context.janisDisplacedArchiveEntries(plan.archives, profileId: profileId) },
                publish: {
                    if !plan.archives.isEmpty, !context.deliverJanisArchives(profileId: profileId) {
                        plan.result["archivePending"] = "true"
                    }
                    for target in closeTargets { target.engine?.finishApprovedAgentClose() }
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
            context.browserState.spaceTabState(forSpace: entry.spaceId)?.tree.structure == entry.state.tree.structure
        }) else {
            throw AgentToolError("The browser could not complete the action", code: "unclear_outcome",
                                 nextStep: "Load the current tab list.".localized)
        }
        plan.result["batchId"] = batchId.uuidString
        return plan.result
    }

    func janisUndoBatch(_ arguments: [String: Any], session: AgentSession?) async throws -> [String: String] {
        guard let context, let manager = context.spaceManager, let dbManager = context.dbManager,
              let coordinator = context.sessionPersistenceCoordinator, let commander = context.windows.activeWindow else {
            throw AgentToolError("Open a Lilo window.".localized, code: "needs_user")
        }
        guard let rawId = arguments["batchId"] as? String, let id = UUID(uuidString: rawId) else {
            throw Self.janisStructureConflict
        }
        let visible = (session.map { janisVisibleSpaces($0).map { $0.0 } } ?? manager.spaces).filter { !$0.isPrivate }
        let owner = session?.id.uuidString ?? "janis-local"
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
                var result = ["batchId": batchId.uuidString]
                try await coordinator.persistStructureBatch(
                    id: batchId, owner: owner, expected: expected, inProfile: profileId,
                    previous: { previous }, undo: record,
                    prepare: {
                        if let session, self.janisStopped || session.janisStopped || session.connection.isClosed {
                            throw AgentToolError("Agent actions are stopped", code: "needs_user")
                        }
                        let currentSpaces = session.map { self.janisVisibleSpaces($0).map { $0.0 } } ?? manager.spaces
                        guard spaceIds.isSubset(of: Set(currentSpaces.filter { !$0.isPrivate }.map(\.id))) else {
                            throw Self.janisStructureConflict
                        }
                        let liveTabs = Self.janisLiveTabs(spaceIds.compactMap {
                            context.browserState.spaceTabState(forSpace: $0)
                        })
                        restored = try record.states.map { entry in
                            guard var current = context.browserState.spaceTabState(forSpace: entry.spaceId) else {
                                throw Self.janisStructureConflict
                            }
                            if let session, !self.janisWholeBrowser(session) {
                                let folders = Set(session.folders.values)
                                guard entry.before.tree.janisExcludingFolders(folders).structure
                                    == entry.after.tree.janisExcludingFolders(folders).structure else {
                                    throw Self.janisStructureConflict
                                }
                            }
                            let restoredTree = try Self.janisUndoTree(
                                before: entry.before.tree, after: entry.after.tree, current: current.tree, liveTabs: liveTabs
                            )
                            let restoredProtectedFolders = restoredTree.janisProtectedFolders
                            guard current.tree.janisProtectedFolders.allSatisfy({ restoredProtectedFolders[$0.key] == $0.value }) else {
                                throw Self.janisStructureConflict
                            }
                            let restoredTabIds = restoredTree.janisTabs.map(\.id)
                            guard Set(restoredTabIds).count == restoredTabIds.count else {
                                throw Self.janisStructureConflict
                            }
                            current.tree = restoredTree
                            let original = SpaceTab(spaceId: entry.spaceId, state: entry.before)
                            for tabId in original.index.tabIds {
                                if let owner = context.browserState.owningSpaceId(forTab: tabId), !spaceIds.contains(owner),
                                   SpaceTab(spaceId: entry.spaceId, state: current).index.tabIds.contains(tabId) {
                                    throw Self.janisStructureConflict
                                }
                            }
                            if current.activeTabId == entry.after.activeTabId, entry.before.activeTabId != entry.after.activeTabId {
                                current.activeTabId = entry.before.activeTabId
                            }
                            return (entry.spaceId, SpaceTabStateRepair.repaired(current))
                        }
                        let tabIds = restored.flatMap { $0.state.tree.janisTabs.map(\.id) }
                        guard Set(tabIds).count == tabIds.count else { throw Self.janisStructureConflict }
                        return restored
                    },
                    publish: {
                        if !record.archiveIds.isEmpty, !context.deliverJanisArchives(profileId: profileId) {
                            result["archivePending"] = "true"
                        }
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
                return result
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

    private static func janisLiveTabs(_ states: some Sequence<SpaceTabState>) -> [UUID: StoredTab] {
        Dictionary(states.flatMap { $0.tree.janisTabs.map { ($0.id, $0) } },
                   uniquingKeysWith: { first, _ in first })
    }

    private static func janisUndoTree(before: StoredSidebarTree, after: StoredSidebarTree,
                                      current: StoredSidebarTree, liveTabs: [UUID: StoredTab]) throws -> StoredSidebarTree {
        try StoredSidebarTree(
            pinned: janisUndoNodes(before.pinned, after.pinned, current.pinned, liveTabs: liveTabs),
            unpinned: janisUndoNodes(before.unpinned, after.unpinned, current.unpinned, liveTabs: liveTabs),
            bookmarked: janisUndoNodes(before.bookmarked, after.bookmarked, current.bookmarked, liveTabs: liveTabs)
        )
    }

    private static func janisUndoNodes(_ before: [StoredSidebarNode], _ after: [StoredSidebarNode],
                                       _ current: [StoredSidebarNode], liveTabs: [UUID: StoredTab]) throws -> [StoredSidebarNode] {
        if before.map(\.structure) == after.map(\.structure) { return current }
        let beforeIds = before.map(\.id)
        let afterIds = after.map(\.id)
        let currentIds = current.map(\.id)
        let beforeById = Dictionary(uniqueKeysWithValues: before.map { ($0.id, $0) })
        let afterById = Dictionary(uniqueKeysWithValues: after.map { ($0.id, $0) })
        var liveById = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })
        let relocated = Set(beforeIds.difference(from: afterIds).map { change in
            switch change {
            case let .insert(_, id, _), let .remove(_, id, _): id
            }
        })
        let comparable = Set(currentIds).intersection(afterIds)
        let expectedOrder = afterIds.filter(comparable.contains)
        let liveOrder = currentIds.filter(comparable.contains)

        for saved in after {
            let prior = beforeById[saved.id]
            let moved = relocated.contains(saved.id)
            guard moved || prior?.structure != saved.structure else { continue }
            guard let live = liveById[saved.id] else { throw janisStructureConflict }
            if moved {
                guard Set(expectedOrder.prefix(while: { $0 != saved.id }))
                        == Set(liveOrder.prefix(while: { $0 != saved.id })) else {
                    throw janisStructureConflict
                }
            }
            if case let .folder(old) = prior, case let .folder(committed) = saved, case var .folder(folder) = live {
                let children = try janisUndoNodes(old.children, committed.children, folder.children, liveTabs: liveTabs)
                let oldFields = StoredSidebarNode.folder(janisFolderWithoutChildren(old)).structure
                let committedFields = StoredSidebarNode.folder(janisFolderWithoutChildren(committed)).structure
                if oldFields != committedFields || moved {
                    guard StoredSidebarNode.folder(janisFolderWithoutChildren(folder)).structure == committedFields else {
                        throw janisStructureConflict
                    }
                    var restored = old
                    restored.isUnlocked = folder.isUnlocked
                    restored.isCollapsed = folder.isCollapsed
                    folder = restored
                }
                folder.children = children
                liveById[saved.id] = .folder(folder)
            } else {
                guard live.structure == saved.structure else { throw janisStructureConflict }
                liveById[saved.id] = prior.map { janisRestoringNode($0, liveTabs: liveTabs) }
            }
        }
        var result = currentIds.filter { !relocated.contains($0) }.compactMap { liveById[$0] }
        var anchor = result.endIndex
        for prior in before.reversed() {
            if relocated.contains(prior.id) {
                if afterById[prior.id] == nil, liveById[prior.id] != nil { throw janisStructureConflict }
                result.insert(liveById[prior.id] ?? janisRestoringNode(prior, liveTabs: liveTabs), at: anchor)
            } else if let index = result.firstIndex(where: { $0.id == prior.id }) {
                anchor = index
            }
        }
        return result
    }

    private static func janisFolderWithoutChildren(_ folder: StoredFolder) -> StoredFolder {
        var folder = folder
        folder.children = []
        return folder
    }

    private static func janisRestoringNode(_ node: StoredSidebarNode, liveTabs: [UUID: StoredTab]) -> StoredSidebarNode {
        switch node {
        case let .tab(saved):
            guard var live = liveTabs[saved.id], live.kind == saved.kind else { return node }
            if live.isClosed && !saved.isClosed { return node }
            if live.isPinned != saved.isPinned || live.isBookmarked != saved.isBookmarked {
                live.isPinned = saved.isPinned
                live.isBookmarked = saved.isBookmarked
                live.syncHomeSnapshot()
            }
            if !live.isClosed && saved.isClosed { live.restoreHomeSnapshot() }
            live.isClosed = saved.isClosed
            return .tab(live)
        case var .folder(folder):
            folder.children = folder.children.map { janisRestoringNode($0, liveTabs: liveTabs) }
            return .folder(folder)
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
        try janisPlanPlacement(targets, destination: destination, folderId: folderId,
                               wholeBrowser: janisWholeBrowser(session), allowedFolders: Set(session.folders.values),
                               plan: plan, commander: commander)
    }

    private func janisPlanPlacement(_ targets: [(Space, Tab)], destination: Space, folderId: UUID?,
                                    wholeBrowser: Bool, allowedFolders: Set<UUID>,
                                    plan: StructurePlan, commander: MainWindowController) throws {
        guard let context, let manager = context.spaceManager, let coordinator = context.sessionPersistenceCoordinator else {
            throw AgentToolError("Open a Lilo window.".localized, code: "needs_user")
        }
        let spaceId = destination.id
        try plan.include(destination, from: context.browserState)
        for (source, _) in targets { try plan.include(source, from: context.browserState) }
        let staged = plan.staged
        plan.touched.formUnion(targets.map { $0.0.id })
        plan.touched.insert(spaceId)
        var placements: [BrowserCommand] = []
        let destinationTab = staged.space(id: spaceId)?.spaceTab
        if let folderId {
            guard let folder = destinationTab?.folder(id: folderId), !folder.isSplit, folder.lock == nil,
                  wholeBrowser || allowedFolders.contains(folderId) else {
                throw AgentToolError("Destination folder is unavailable".localized, code: "not_found")
            }
        } else if !wholeBrowser {
            throw AgentToolError("Destination folder is unavailable".localized, code: "not_found")
        }
        for (source, tab) in targets {
            if source.id != spaceId {
                try staged.mutate(.moveTabToSpace(tabId: tab.id, sourceSpaceId: source.id, targetSpaceId: spaceId, allowsPinnedTabs: true))
            }
            guard let section = folderId.flatMap({ destinationTab?.section(of: $0) })
                    ?? staged.space(id: spaceId)?.spaceTab.section(of: tab.id) else {
                throw Self.janisStructureConflict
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
            throw AgentToolError(unsafe String(format: "Folder contains %lld tabs.".localized, Int64(count)), code: "conflict",
                                 nextStep: "Move or archive the tabs first.".localized)
        }
        return .deleteFolder(spaceId: spaceId, folderId: folderId)
    }

    func janisAutoDedupe(tabId: UUID, commander: MainWindowController) async throws -> String? {
        guard let context, let (spaceId, tab) = context.browserState.durableTab(for: tabId),
              let space = context.spaceManager?.space(with: spaceId), !space.isPrivate,
              space.autoDedupe == true, tab.kind == .web, let key = Self.janisDedupeKey(tab.url) else { return nil }
        let tabs = context.browserState.structuralProjection(forSpace: spaceId)?.tabs ?? []
        let plan = StructurePlan()
        try janisPlanDedupe(space: space, visibleIds: Set(tabs.filter { $0.kind == .web }.map(\.id)),
                           matching: key, plan: plan, commander: commander)
        let result = try await janisCommit(plan, session: nil) {
            guard let (currentSpaceId, current) = context.browserState.durableTab(for: tabId) else { return false }
            return currentSpaceId == spaceId && Self.janisDedupeKey(current.url) == key
                && context.spaceManager?.space(with: spaceId)?.autoDedupe == true
        }
        return result["batchId"]
    }

    private func janisPlanDedupe(_ arguments: [String: Any], session: AgentSession, plan: StructurePlan,
                                 commander: MainWindowController) throws {
        let visible = janisVisibleSpaces(session)
        guard let rawId = arguments["spaceId"] as? String, let spaceId = UUID(uuidString: rawId),
              let (space, tabs) = visible.first(where: { $0.0.id == spaceId && !$0.0.isPrivate }) else {
            throw AgentToolError("Destination Space is unavailable".localized, code: "not_found")
        }
        try janisPlanDedupe(space: space, visibleIds: Set(tabs.map(\.id)), plan: plan, commander: commander)
    }

    /// janis: A local report an agent opens again holds nothing of its own: the newer copy replaces it, history and all.
    static func janisIsReport(_ tab: Tab) -> Bool { tab.url?.isFileURL == true }

    private static func janisDedupeKey(_ url: URL?) -> String? {
        guard let url, var components = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return nil }
        components.fragment = nil
        return components.string
    }

    private func janisPlanDedupe(space: Space, visibleIds: Set<UUID>, matching key: String? = nil,
                                 plan: StructurePlan, commander: MainWindowController) throws {
        let spaceId = space.id
        guard let context, let snapshot = context.browserState.space(id: spaceId) else {
            throw AgentToolError("Destination Space is unavailable".localized, code: "not_found")
        }
        let persistedStates = context.windows.activeWindow?.loadPersistedInteractionStates(for: space) ?? [:]
        let liveHost = context.browserState.liveHost(for: spaceId)
        try plan.include(space, from: context.browserState)
        let stagedTabs = plan.staged.structuralProjection(forSpace: spaceId)?.tabs ?? []
        let projected = stagedTabs.filter { visibleIds.contains($0.id) && !$0.isClosed }
            .map { context.browserState.runtimeOverlay.applied(to: $0) }
        let active = Set(context.windows.windows(showing: spaceId).compactMap { $0.tabManager.activeOpenTabId })
            .union([snapshot.spaceTab.state.activeTabId].compactMap { $0 })
        let candidates = projected.compactMap { tab -> (String, Tab)? in
            guard let urlKey = Self.janisDedupeKey(tab.url), key == nil || urlKey == key else { return nil }
            return (urlKey, tab)
        }
        let duplicates = Dictionary(grouping: candidates, by: { $0.0 }).values.flatMap { group -> [Tab] in
            let ranked = group.map(\.1).sorted { lhs, rhs in
                let left = lhs.lastActiveAt ?? .distantPast
                let right = rhs.lastActiveAt ?? .distantPast
                return left == right ? lhs.id.uuidString < rhs.id.uuidString : left > right
            }
            return ranked.dropFirst().filter { tab in
                let engine = context.browserState.liveEngine(forTab: tab.id)
                let hasHistory = engine.map { $0.wkWebView.canGoBack || $0.wkWebView.canGoForward }
                    ?? (liveHost?.interactionState(for: tab.id) != nil)
                let report = Self.janisIsReport(tab)
                return !active.contains(tab.id) && !context.browserState.displayedTabIds.contains(tab.id) && !tab.isPinned && !tab.isBookmarked && !tab.hasUnsavedFormData
                    && JanisNotes.path(tab.url) == nil && tab.customTitle == nil && !tab.neverSleep
                    && (report || (snapshot.interactionStates[tab.id] == nil && persistedStates[tab.id] == nil && !hasHistory))
                    && engine?.isFormDirty != true
                    && plan.staged.space(id: spaceId)?.spaceTab.protectingFolder(of: tab.id) == nil
            }
        }
        plan.result["closed"] = String(duplicates.count)
        guard !duplicates.isEmpty else { return }
        try janisPlanClose(duplicates.map { (space, $0) }, plan: plan, commander: commander, dedupe: true)
    }

    private func janisPlanClose(_ arguments: [String: Any], session: AgentSession, plan: StructurePlan,
                                commander: MainWindowController, dedupe: Bool = false, archive: Bool = false) throws {
        guard let numbers = arguments["tabIds"] as? [Int], !numbers.isEmpty, Set(numbers).count == numbers.count else {
            throw AgentToolError("Supply unique tab IDs.".localized, code: "unsupported")
        }
        let targets = try numbers.map { number -> (Space, Tab) in
            guard let (space, tab, _) = janisStagedTarget(number, session: session, plan: plan) else { throw janisMissingTabs(session) }
            return (space, tab)
        }
        try janisPlanClose(targets, plan: plan, commander: commander, dedupe: dedupe, archive: archive)
    }

    private func janisPlanClose(_ targets: [(Space, Tab)], plan: StructurePlan, commander: MainWindowController,
                                dedupe: Bool = false, archive: Bool = false) throws {
        guard let context else { throw AgentToolError("Open a Lilo window.".localized, code: "needs_user") }
        guard let profileId = targets.first?.0.profileId,
              targets.allSatisfy({ !$0.0.isPrivate && $0.0.profileId == profileId }) else {
            throw AgentToolError("Choose tabs from one persistent profile.".localized, code: "conflict")
        }
        for (space, _) in targets { try plan.include(space, from: context.browserState) }
        let staged = plan.staged
        plan.touched.formUnion(targets.map { $0.0.id })
        for (space, tab) in targets {
            if dedupe, let snapshot = context.browserState.space(id: space.id),
               context.browserState.displayedTabIds.contains(tab.id)
                   || (!Self.janisIsReport(tab) && snapshot.interactionStates[tab.id] != nil)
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
        plan.closeTargets.append(contentsOf: targets.map { $0.1.id })
        plan.closeChecks.append {
            for (_, tab) in targets {
                guard let (_, durable) = context.browserState.durableTab(for: tab.id) else { continue }
                let engine = context.browserState.liveEngine(forTab: tab.id)
                if context.browserState.runtimeOverlay.applied(to: durable).hasUnsavedFormData
                    || engine?.isFormDirty == true {
                    throw AgentToolError("Tab has unsaved input.".localized, code: "conflict",
                                         nextStep: "Save the input in Lilo, then retry.".localized)
                }
            }
        }
        if dedupe || archive {
            plan.checks.append {
                targets.allSatisfy { _, tab in
                    guard let (liveSpace, liveTab) = context.browserState.durableTab(for: tab.id) else { return false }
                    let engine = context.browserState.liveEngine(forTab: tab.id)
                    if archive {
                        return !context.isBusy(context.browserState.runtimeOverlay.applied(to: liveTab), engine: engine)
                    }
                    let current = context.browserState.runtimeOverlay.applied(to: liveTab)
                    let space = context.browserState.space(id: liveSpace)
                    return Self.janisDedupeKey(current.url) == Self.janisDedupeKey(tab.url)
                        && !current.isPinned && !current.isBookmarked && !current.neverSleep && current.customTitle == nil
                        && !context.browserState.displayedTabIds.contains(tab.id)
                        && space?.spaceTab.state.activeTabId != tab.id
                        && space?.spaceTab.protectingFolder(of: tab.id) == nil
                        && (Self.janisIsReport(current) || space?.interactionStates[tab.id] == nil)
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

extension AgentControl {
    private func janisCheckpointSpaces(session: AgentSession?) -> [Space] {
        guard let context else { return [] }
        let spaces = session.map { janisVisibleSpaces($0).map(\.0) } ?? context.spaceManager?.spaces ?? []
        return spaces.filter { !$0.isPrivate && janisProfile(of: $0) != .disposable }
    }

    private func janisCheckpointStore(_ profileId: UUID) throws -> SpaceTabStateStore {
        guard let manager = context?.dbManager else { throw Self.janisStructureConflict }
        return try SpaceTabStateStore(dbPool: manager.pool(for: profileId))
    }

    private func janisCheckpointProfile(_ arguments: [String: Any], session: AgentSession) throws -> UUID {
        guard janisWholeBrowser(session), let raw = arguments["profileId"] as? String,
              let id = UUID(uuidString: raw), janisCheckpointSpaces(session: session).contains(where: { $0.profileId == id }) else {
            throw AgentToolError("Destination Space is unavailable".localized, code: "not_found",
                                 nextStep: "Load the current tab list.".localized)
        }
        return id
    }

    func janisCheckpoints(_ profileId: UUID) throws -> [[String: String]] {
        try janisCheckpointStore(profileId).checkpoints()
    }

    func janisCheckpointTool(_ name: String, _ arguments: [String: Any], session: AgentSession) async throws -> Any {
        let profileId = try janisCheckpointProfile(arguments, session: session)
        switch name {
        case "checkpoint_list": return try janisCheckpoints(profileId)
        case "checkpoint_create":
            let spaces = janisCheckpointSpaces(session: session).filter { $0.profileId == profileId }
            do {
                let id = try janisSaveCheckpoint(spaces, profileId: profileId, automatic: false)
                return ["checkpointId": id?.uuidString ?? ""]
            } catch SessionPersistenceCoordinator.StructureReservationError.busy {
                throw AgentToolError("The sidebar is busy".localized, code: "busy",
                                     nextStep: "Retry after the sidebar drag ends.".localized)
            }
        default:
            guard let raw = arguments["checkpointId"] as? String, let id = UUID(uuidString: raw) else {
                throw Self.janisMissingCheckpoint
            }
            return try await janisRestoreCheckpoint(id, profileId: profileId, session: session)
        }
    }

    private static var janisMissingCheckpoint: AgentToolError {
        AgentToolError("Checkpoint is unavailable".localized, code: "not_found", nextStep: "List checkpoints.".localized)
    }

    func janisAutomaticCheckpoints() throws {
        for (profileId, spaces) in Dictionary(grouping: janisCheckpointSpaces(session: nil), by: \.profileId) {
            _ = try janisSaveCheckpoint(spaces, profileId: profileId, automatic: true)
        }
    }

    private func janisSaveCheckpoint(_ spaces: [Space], profileId: UUID, automatic: Bool) throws -> UUID? {
        guard let context, let coordinator = context.sessionPersistenceCoordinator else { throw Self.janisStructureConflict }
        let store = try janisCheckpointStore(profileId)
        return try coordinator.withStructureReservation(spaces: Set(spaces.map(\.id))) {
            let snapshots = try spaces.compactMap { space -> SpaceTabStateStore.CheckpointSpace? in
                guard !context.unreadableSpaceIds.contains(space.id) else { return nil }
                let state = try context.browserState.spaceTabState(forSpace: space.id) ?? store.load(spaceId: space.id)
                return .init(id: space.id, state: state ?? .init(activeTabId: nil, activationHistory: [], tree: .empty), metadata: space)
            }
            return try store.saveCheckpoint(snapshots, now: Date(), automatic: automatic)
        }
    }

    func janisRestoreCheckpoint(_ id: UUID, profileId: UUID, session: AgentSession? = nil) async throws -> [String: String] {
        guard let context, let window = context.windows.activeWindow else { throw Self.janisStructureConflict }
        let spaces = janisCheckpointSpaces(session: session).filter { $0.profileId == profileId }
        let store = try janisCheckpointStore(profileId)
        guard let saved = try store.checkpoint(id) else { throw Self.janisMissingCheckpoint }
        let byId = Dictionary(uniqueKeysWithValues: spaces.map { ($0.id, $0) })
        guard let coordinator = context.sessionPersistenceCoordinator, let manager = context.spaceManager else {
            throw Self.janisStructureConflict
        }
        let plan = StructurePlan()
        for space in spaces {
            guard !context.unreadableSpaceIds.contains(space.id) else { throw Self.janisStructureConflict }
            if context.browserState.space(id: space.id) == nil {
                context.browserState.storeSpace(id: space.id, snapshot: window.restoredSpaceSnapshot(for: space))
            }
            try plan.include(space, from: context.browserState)
        }
        let savedIds = Set(saved.flatMap { $0.state.tree.janisTabs.map(\.id) })
        var available = spaces.flatMap { plan.previous[$0.id]?.tree.janisTabs ?? [] }
            .filter { !$0.isClosed && $0.kind == .web }
        var restored: [(spaceId: UUID, state: SpaceTabState)] = try saved.map { entry in
            guard byId[entry.id] != nil else { throw Self.janisStructureConflict }
            return (entry.id, Self.janisReconcileCheckpoint(entry.state, available: &available, savedIds: savedIds))
        }
        var destinations: [UUID: UUID] = [:]
        var openDestinations: Set<UUID> = []
        for entry in restored {
            for tab in entry.state.tree.janisTabs {
                destinations[tab.id] = entry.spaceId
                if !tab.isClosed { openDestinations.insert(tab.id) }
            }
        }
        let restoredIds = Set(restored.map(\.spaceId))
        for space in spaces where !restoredIds.contains(space.id) {
            guard var current = plan.previous[space.id] else { throw Self.janisStructureConflict }
            let leaving = Set(current.tree.janisTabs.map(\.id).filter { destinations[$0] != nil })
            guard !leaving.isEmpty else { continue }
            current.tree = current.tree.janisRemovingTabs(leaving)
            restored.append((space.id, SpaceTabStateRepair.repaired(current)))
        }
        for entry in restored {
            guard let space = byId[entry.spaceId], let current = plan.previous[space.id] else {
                throw Self.janisStructureConflict
            }
            let state = entry.state
            let live = context.browserState.structuralProjection(forSpace: space.id)?.tabs ?? []
            let removed = live.filter {
                !$0.isClosed && !openDestinations.contains($0.id)
                    && (restoredIds.contains(space.id) || destinations[$0.id] != nil)
            }
            let locked = current.tree.janisLockedTabIds
            guard current.tree == state.tree || (locked.isEmpty && state.tree.janisLockedTabIds.isEmpty) else {
                throw Self.janisStructureConflict
            }
            for tab in removed {
                guard let url = tab.url, tab.kind == .web,
                      !context.isBusy(tab, engine: context.browserState.liveEngine(forTab: tab.id)) else {
                    throw Self.janisStructureConflict
                }
                plan.archives.append(.init(spaceId: space.id, url: url, title: tab.title))
            }
            plan.publications.append {
                let removedIds = Set(removed.map(\.id))
                if let host = context.windows.windows(showing: space.id).first {
                    removedIds.forEach(host.tabManager.discardPreparedTabRuntime)
                } else {
                    context.browserState.discardParkedEngines(removedIds, spaceId: space.id) { context.discardEngine($0) }
                }
            }
            plan.checks.append {
                removed.allSatisfy {
                    let tab = context.browserState.runtimeOverlay.applied(to: $0)
                    return !context.isBusy(tab, engine: context.browserState.liveEngine(forTab: tab.id))
                }
            }
            plan.staged.storeSpace(id: space.id, snapshot: .init(spaceTab: SpaceTab(spaceId: space.id, state: state), engines: [:]))
            plan.touched.insert(space.id)
        }
        plan.publications.append {
            for (tabId, destinationId) in destinations where openDestinations.contains(tabId) {
                guard let sourceId = context.browserState.owningSpaceId(forTab: tabId), sourceId != destinationId,
                      let source = byId[sourceId], let target = byId[destinationId] else { continue }
                Self.janisPublishMove(tabId: tabId, from: source, to: target, context: context,
                                      commander: window, coordinator: coordinator, manager: manager)
            }
            let changes = context.browserState.restoreJanisStructures(restored)
            guard let first = changes.first else { return }
            let change = BrowserChangeSet(spaceId: first.spaceId, stateChanges: changes)
            window.browserRuntimeCoordinator.applyRuntimeProjection(from: change)
            window.emitBrowserChangeToAllWindows(change)
            self.refreshControlledTabs()
        }
        let ids = plan.touched
        return try await janisCommit(plan, session: session) {
            ids.isSubset(of: Set(self.janisCheckpointSpaces(session: session).filter { $0.profileId == profileId }.map(\.id)))
        }
    }

    private static func janisReconcileCheckpoint(_ saved: SpaceTabState, available: inout [StoredTab],
                                                 savedIds: Set<UUID>) -> SpaceTabState {
        var result = saved
        var replacements: [UUID: UUID] = [:]
        func reconcile(_ nodes: [StoredSidebarNode]) -> [StoredSidebarNode] {
            nodes.map { node in
                switch node {
                case var .folder(folder):
                    folder.children = reconcile(folder.children)
                    return .folder(folder)
                case var .tab(tab):
                    guard !tab.isClosed, let url = tab.url, tab.kind == .web,
                          let index = available.firstIndex(where: { $0.id == tab.id })
                            ?? available.firstIndex(where: { $0.url == url && !savedIds.contains($0.id) }) else { return node }
                    let live = available.remove(at: index)
                    replacements[tab.id] = live.id
                    tab.id = live.id
                    tab.url = live.url
                    tab.title = live.title
                    return .tab(tab)
                }
            }
        }
        result.tree.pinned = reconcile(saved.tree.pinned)
        result.tree.unpinned = reconcile(saved.tree.unpinned)
        result.tree.bookmarked = reconcile(saved.tree.bookmarked)
        result.activeTabId = result.activeTabId.map { replacements[$0] ?? $0 }
        result.activationHistory = result.activationHistory.map { replacements[$0] ?? $0 }
        return SpaceTabStateRepair.repaired(result)
    }
}

private extension StoredSidebarTree {
    func janisExcludingFolders(_ allowed: Set<UUID>) -> Self {
        func excluding(_ nodes: [StoredSidebarNode]) -> [StoredSidebarNode] {
            nodes.compactMap { node in
                guard case var .folder(folder) = node else { return node }
                guard !allowed.contains(folder.id) else { return nil }
                folder.children = excluding(folder.children)
                return .folder(folder)
            }
        }
        return .init(pinned: excluding(pinned), unpinned: excluding(unpinned), bookmarked: excluding(bookmarked))
    }

    func janisRemovingTabs(_ ids: Set<UUID>) -> Self {
        func removing(_ nodes: [StoredSidebarNode]) -> [StoredSidebarNode] {
            nodes.compactMap { node in
                switch node {
                case let .tab(tab): return ids.contains(tab.id) ? nil : node
                case var .folder(folder):
                    folder.children = removing(folder.children)
                    return .folder(folder)
                }
            }
        }
        return .init(pinned: removing(pinned), unpinned: removing(unpinned), bookmarked: removing(bookmarked))
    }

    var janisTabs: [StoredTab] {
        func tabs(_ node: StoredSidebarNode) -> [StoredTab] {
            switch node {
            case let .tab(tab): [tab]
            case let .folder(folder): folder.children.flatMap(tabs)
            }
        }
        return (pinned + unpinned + bookmarked).flatMap(tabs)
    }

    var janisProtectedFolders: [UUID: StoredFolder] {
        var result: [UUID: StoredFolder] = [:]
        func visit(_ nodes: [StoredSidebarNode]) {
            for case let .folder(folder) in nodes {
                if folder.lock != nil { result[folder.id] = folder }
                visit(folder.children)
            }
        }
        visit(pinned + unpinned + bookmarked)
        return result
    }

    var janisLockedTabIds: Set<UUID> {
        func protected(_ nodes: [StoredSidebarNode], locked: Bool) -> [UUID] {
            nodes.flatMap { node in
                switch node {
                case let .tab(tab): locked ? [tab.id] : []
                case let .folder(folder): protected(folder.children, locked: locked || folder.lock != nil)
                }
            }
        }
        return Set(protected(pinned + unpinned + bookmarked, locked: false))
    }
}

extension AgentControl {
    private func janisReadRules() -> String? {
        let file = janisRulesFileOverride
            ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: ".config/lilo-janis/rules.yaml")
        do {
            janisRules.reload(try String(contentsOf: file, encoding: .utf8))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            janisRules.reload("")
        } catch {
            JanisRules.placements = []
            return unsafe String(format: "rules.yaml line %lld: invalid rule or unreadable file".localized, Int64(1))
        }
        // An invalid file names no folders: the idle sweep then leaves every folder alone.
        JanisRules.placements = janisRules.invalidLine == nil
            ? Set(janisRules.rules.compactMap { rule in rule.folder.map { JanisRules.Placement(space: rule.space, folder: $0) } })
            : []
        return janisRules.invalidLine.map {
            unsafe String(format: "rules.yaml line %lld: invalid rule or unreadable file".localized, Int64($0))
        }
    }

    /// The Space and folder pairs sorting rules fill: their tabs go idle like loose tabs. An unreadable rules file names none.
    func janisSortingPlacements() -> Set<JanisRules.Placement> {
        guard !ProcessInfo.isRunningUnderXCTest || janisRulesFileOverride != nil else { return [] }
        _ = janisReadRules()
        return JanisRules.placements
    }

    func janisExplainRules(_ input: [String: Any]) throws -> [String: Any] {
        guard let url = input["url"] as? String, URLComponents(string: url)?.host != nil else {
            throw AgentToolError("Supply a URL with a host.".localized, code: "unsupported")
        }
        let warning = janisReadRules()
        var result: [String: Any] = [
            "matches": janisRules.matches(url: url, title: input["title"] as? String ?? "").enumerated().map { index, rule in
                ["line": rule.line, "space": rule.space, "folder": rule.folder ?? "", "patterns": rule.patterns,
                 "selected": index == 0] as [String: Any]
            },
            "selection": "first_match"
        ]
        if let warning { result["warning"] = warning }
        return result
    }

    func janisScheduleRule(for tabId: UUID) {
        guard !ProcessInfo.isRunningUnderXCTest || janisRulesFileOverride != nil else { return }
        janisPendingRuleTabs[tabId] = Date().addingTimeInterval(60)
        janisRunPendingRules()
    }

    func janisRunPendingRules() {
        guard !janisPendingRuleTabs.isEmpty, !janisRuleSweepRunning else { return }
        janisRuleSweepRunning = true
        Task { @MainActor in
            defer { janisRuleSweepRunning = false }
            let warning = janisReadRules()
            if let warning, warning != janisRulesWarning {
                BrowserContext.logger.warning("\(warning, privacy: .public)")
            }
            janisRulesWarning = warning
            let now = Date()
            janisPendingRuleTabs = janisPendingRuleTabs.filter { $0.value >= now }
            for tabId in Array(janisPendingRuleTabs.keys) {
                do {
                    if try await janisApplyRules(tabId: tabId, session: nil, rules: janisRules) != nil {
                        janisPendingRuleTabs.removeValue(forKey: tabId)
                    }
                } catch {
                    BrowserContext.logger.debug("Rule placement: \(error.localizedDescription, privacy: .private)")
                }
            }
        }
    }

    func janisApplyRuleTool(_ input: [String: Any], session: AgentSession) async throws -> [String: String] {
        guard let (_, tab, _) = janisTarget(input["tabId"], session: session) else { throw janisMissingTabs(session) }
        let warning = janisReadRules()
        var result = try await janisApplyRules(tabId: tab.id, session: session, rules: janisRules) ?? ["matched": "false"]
        result["warning"] = warning
        return result
    }

    func janisApplyRules(tabId: UUID, session: AgentSession?, rules: JanisRules) async throws -> [String: String]? {
        guard let context, let window = context.windows.activeWindow,
              let manager = context.spaceManager,
              let (sourceId, durable) = context.browserState.durableTab(for: tabId),
              let source = manager.space(with: sourceId), !source.isPrivate, janisProfile(of: source) != .disposable,
              !durable.isClosed, durable.kind == .web, let url = durable.url else { return nil }
        let tab = context.browserState.runtimeOverlay.applied(to: durable)
        guard let rule = rules.matches(url: url.absoluteString, title: tab.title).first else { return nil }
        let spaces = janisCheckpointSpaces(session: session)
        let destinations = spaces.filter { $0.profileId == source.profileId && $0.name == rule.space }
        guard destinations.count == 1, let destination = destinations.first else {
            throw AgentToolError("Destination Space is unavailable".localized, code: "not_found",
                                 nextStep: "Fix rules.yaml.".localized)
        }
        if context.browserState.space(id: destination.id) == nil {
            context.browserState.storeSpace(id: destination.id, snapshot: window.restoredSpaceSnapshot(for: destination))
        }
        let plan = StructurePlan()
        var folderId: UUID?
        if let name = rule.folder {
            let folders = context.browserState.structuralProjection(forSpace: destination.id)?.folders.filter { $0.name == name } ?? []
            guard folders.count <= 1 else {
                throw AgentToolError("Destination folder is unavailable".localized, code: "not_found",
                                     nextStep: "Fix rules.yaml.".localized)
            }
            if let folder = folders.first {
                folderId = folder.id
            } else {
                // janis: a folder goes with its last tab, so a rule brings its folder back instead of failing.
                let id = UUID()
                try plan.include(destination, from: context.browserState)
                guard let spaceTab = plan.staged.space(id: destination.id)?.spaceTab else { throw Self.janisStructureConflict }
                let command = try Self.janisFolderCommand("folder_create", title: name, folderId: id, spaceTab: spaceTab)
                try plan.staged.mutate(command)
                plan.touched.insert(destination.id)
                plan.publications.append {
                    let host = context.windows.windows(showing: destination.id).first ?? window
                    _ = try? host.applyBrowserCommand(command, structureCommitted: true)
                }
                folderId = id
            }
        }
        guard context.browserState.space(id: sourceId)?.spaceTab.protectingFolder(of: tabId) == nil else {
            throw Self.janisStructureConflict
        }
        try janisPlanPlacement([(source, tab)], destination: destination, folderId: folderId,
                               wholeBrowser: session.map { janisWholeBrowser($0) } ?? true,
                               allowedFolders: Set(session?.folders.values.map { $0 } ?? []), plan: plan, commander: window)
        return try await janisCommit(plan, session: session) {
            guard let session else { return true }
            return self.janisTarget(self.number(for: tabId), session: session)?.1.id == tabId
                && self.janisVisibleSpaces(session).contains { $0.0.id == destination.id }
                && (self.janisWholeBrowser(session) || folderId.map(session.folders.values.contains) == true)
        }
    }
}

extension MainWindowController {
    func scheduleAutomaticDedupe(_ tabId: UUID) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                guard let batchId = try await context.agentControl.janisAutoDedupe(tabId: tabId, commander: self),
                      let undoManager = unsafe window?.undoManager else { return }
                undoManager.registerUndo(withTarget: self) { controller in
                    Task { @MainActor in
                        do {
                            _ = try await controller.context.agentControl.janisUndoBatch(["batchId": batchId], session: nil)
                        } catch {
                            guard let window = unsafe controller.window else { return }
                            let alert = NSAlert()
                            alert.messageText = error.localizedDescription
                            alert.beginSheetModal(for: window, completionHandler: nil)
                        }
                    }
                }
                undoManager.setActionName("Close Duplicate Tabs".localized)
            } catch {
                BrowserContext.logger.debug("Automatic dedupe: \(error.localizedDescription, privacy: .private)")
            }
        }
    }
}
