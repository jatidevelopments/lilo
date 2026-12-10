import Foundation
import GRDB

/// Owns the write path for per-space tab state, routing each write to the profile's live
/// `SessionPersistence` when one exists, or to the profile's pool otherwise.
@MainActor
final class SessionPersistenceCoordinator {
    // janis: Reservations cover the live mutation as well as the storage commit.
    enum StructureReservationError: Error { case busy }
    private let draggingWindows = NSHashTable<MainWindowController>.weakObjects()
    private var reservedSpaces: Set<UUID> = []
    private let dbManager: DatabaseManager
    private let liveStore: (UUID) -> SessionPersistence?

    init(dbManager: DatabaseManager, liveStore: @escaping (UUID) -> SessionPersistence?) {
        self.dbManager = dbManager
        self.liveStore = liveStore
    }

    func setSidebarDragActive(_ active: Bool, in window: MainWindowController) {
        if active {
            draggingWindows.add(window)
        } else {
            draggingWindows.remove(window)
        }
    }

    private func waitForSidebarDrag() async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(10)
        while !draggingWindows.allObjects.isEmpty {
            guard clock.now < deadline else { throw StructureReservationError.busy }
            try await clock.sleep(until: min(deadline, clock.now + .milliseconds(50)))
        }
        try Task.checkCancellation()
    }

    func withStructureReservation<T>(spaces: Set<UUID>, perform: () throws -> T) throws -> T {
        let ordered = spaces.sorted { $0.uuidString < $1.uuidString }
        guard ordered.allSatisfy({ !reservedSpaces.contains($0) }) else { throw StructureReservationError.busy }
        for spaceId in ordered { reservedSpaces.insert(spaceId) }
        defer { reservedSpaces.subtract(spaces) }
        return try perform()
    }

    func structureRevisions(for spaceIds: Set<UUID>, inProfile profileId: UUID) throws -> [UUID: Int64] {
        try SpaceTabStateStore(dbPool: dbManager.pool(for: profileId)).structureRevisions(for: spaceIds)
    }

    func persistStructureBatch(
        _ batch: SpaceTabStateStore.StructureBatch,
        states: [(spaceId: UUID, state: SpaceTabState)],
        inProfile profileId: UUID
    ) async throws {
        try await waitForSidebarDrag()
        try withStructureReservation(spaces: Set(batch.revisions.keys)) {
            if let persistence = liveStore(profileId) {
                try persistence.saveStructureBatch(batch, states: states)
            } else {
                try SpaceTabStateStore(dbPool: dbManager.pool(for: profileId)).saveStructureBatch(batch, states: states)
            }
        }
    }

    func persistSpaceTabState(_ state: SpaceTabState, spaceId: UUID, inProfile profileId: UUID) throws {
        if let persistence = liveStore(profileId) {
            try persistence.saveSpaceTabState(state, spaceId: spaceId)
            return
        }
        let tabPool = try dbManager.pool(for: profileId)
        try SpaceTabStateStore(dbPool: tabPool).saveMany([(spaceId: spaceId, state: state)])
    }

    func persistSpaceTabStates(_ states: [(spaceId: UUID, state: SpaceTabState)], inProfile profileId: UUID) throws {
        if let persistence = liveStore(profileId) {
            try persistence.saveSpaceTabStates(states)
            return
        }
        let tabPool = try dbManager.pool(for: profileId)
        try SpaceTabStateStore(dbPool: tabPool).saveMany(states)
    }

    func persistMovedSpaceTabStates(
        _ sourceState: BrowserSpaceChange,
        sourceProfileId: UUID,
        _ targetState: BrowserSpaceChange,
        targetProfileId: UUID
    ) throws {
        if sourceProfileId == targetProfileId {
            try persistSpaceTabStates(
                [
                    (spaceId: sourceState.spaceId, state: sourceState.state),
                    (spaceId: targetState.spaceId, state: targetState.state)
                ],
                inProfile: sourceProfileId
            )
            return
        }

        // Target first: if its write fails the moved tab is still in the source row, so nothing is lost.
        try persistSpaceTabState(targetState.state, spaceId: targetState.spaceId, inProfile: targetProfileId)
        try persistSpaceTabState(sourceState.state, spaceId: sourceState.spaceId, inProfile: sourceProfileId)
    }

    func deleteSpaceTabState(forSpace spaceId: UUID, inProfile profileId: UUID) throws {
        let pool = try dbManager.pool(for: profileId)
        try SpaceTabStateStore(dbPool: pool).delete(spaceId: spaceId)
    }
}
