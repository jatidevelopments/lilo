import Foundation
import GRDB
import os

struct SpaceTabStateStore: Sendable {
    private let dbPool: DatabasePool

    /// Bumped once a write or delete of a space's row commits, never before: a state read off the
    /// main actor is still current if the space's generation is unchanged from before the read.
    static let writeGenerations = OSAllocatedUnfairLock(initialState: [UUID: UInt64]())

    init(dbPool: DatabasePool) {
        self.dbPool = dbPool
    }

    /// Nil when the space has no row; throws `SpaceTabStateStoreError` when the row exists but is unreadable (codec, newer Lilo, bad bytes).
    /// Callers must quarantine the row on a throw, then start fresh: never overwrite it.
    func load(spaceId: UUID) throws -> SpaceTabState? {
        try dbPool.read { db in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT version, codec, state FROM spaceTabStates WHERE spaceId = ?",
                arguments: [spaceId.uuidString]
            ) else {
                return nil
            }

            let version: Int = row["version"]
            guard version <= SpaceTabState.currentVersion else {
                throw SpaceTabStateStoreError.writtenByNewerVersion(version)
            }

            let codec: String = row["codec"]
            guard codec == SpaceTabStateCodec.codec else {
                throw SpaceTabStateStoreError.unsupportedCodec(codec)
            }

            let data: Data = row["state"]
            do {
                return SpaceTabStateRepair.repaired(try SpaceTabStateCodec.decode(data))
            } catch {
                throw SpaceTabStateStoreError.undecodable(String(describing: error))
            }
        }
    }

    static let maxQuarantinedRows = 20

    /// Move an unreadable row into `spaceTabStatesQuarantine` and delete the original, so later
    /// saves write fresh state without destroying the evidence. Only the newest `maxQuarantinedRows`
    /// are kept. No-op when the row is absent.
    func quarantine(spaceId: UUID, restoring state: SpaceTabState? = nil) throws {
        try dbPool.write { db in
            try db.execute(
                sql: """
                INSERT INTO spaceTabStatesQuarantine
                (spaceId, version, codec, state, updatedAt, quarantinedAt)
                SELECT spaceId, version, codec, state, updatedAt, ?
                FROM spaceTabStates WHERE spaceId = ?
                """,
                arguments: [Date(), spaceId.uuidString]
            )
            try db.execute(
                sql: "DELETE FROM spaceTabStates WHERE spaceId = ?",
                arguments: [spaceId.uuidString]
            )
            try db.execute(
                sql: "DELETE FROM spaceTabStatesQuarantine WHERE id NOT IN (SELECT id FROM spaceTabStatesQuarantine ORDER BY id DESC LIMIT ?)",
                arguments: [Self.maxQuarantinedRows]
            )
            if let state { try Self.writeManyOn(db: db, states: [(spaceId, state)]) }
        }
    }

    func saveMany(_ states: [(spaceId: UUID, state: SpaceTabState)]) throws {
        try dbPool.write { db in
            try Self.writeManyOn(db: db, states: states)
        }
    }

    // janis: The journal and all affected rows share the profile writer transaction.
    struct StructureBatch: Sendable {
        let id: UUID
        let owner: String
        let revisions: [UUID: Int64]
        var archives: [TabArchive.Entry] = []
        var displacedArchives: [TabArchive.Entry] = []
        var previous: [UUID: SpaceTabState] = [:]
        var undo: UndoRecord?
    }

    enum StructureWriteError: Error, Equatable {
        case staleSpace(UUID)
        case mismatchedSpaces
        case undoConflict
    }

    struct UndoRecord: Sendable {
        let id: UUID
        let states: [(spaceId: UUID, before: SpaceTabState, after: SpaceTabState)]
        let archiveIds: [UUID]
        var displacedArchives: [TabArchive.Entry] = []
    }

    func undoRecord(id: UUID, owner: String) throws -> UndoRecord? {
        try dbPool.read { db in
            guard let batch = try Row.fetchOne(db, sql: """
                SELECT archiveIds, displacedArchives FROM janisStructureBatches WHERE id = ? AND owner = ? AND undone = 0
                """, arguments: [id.uuidString, owner]) else { return nil }
            let rows = try Row.fetchAll(db, sql: """
                SELECT spaceId, previousState, committedState FROM janisStructureBatchSpaces WHERE batchId = ?
                """, arguments: [id.uuidString])
            let states = try rows.map { row in
                let rawId: String = row["spaceId"]
                guard let spaceId = UUID(uuidString: rawId),
                      let before: Data = row["previousState"], let after: Data = row["committedState"] else {
                    throw StructureWriteError.undoConflict
                }
                return (spaceId, try SpaceTabStateCodec.decode(before), try SpaceTabStateCodec.decode(after))
            }
            guard !states.isEmpty else { throw StructureWriteError.undoConflict }
            let archiveIds: Data? = batch["archiveIds"]
            let displaced: Data? = batch["displacedArchives"]
            return UndoRecord(id: id, states: states,
                              archiveIds: try archiveIds.map { try JSONDecoder().decode([UUID].self, from: $0) } ?? [],
                              displacedArchives: try displaced.map { try JSONDecoder().decode([TabArchive.Entry].self, from: $0) } ?? [])
        }
    }

    func structureRevisions(for spaceIds: Set<UUID>) throws -> [UUID: Int64] {
        try dbPool.read { db in
            try Dictionary(uniqueKeysWithValues: spaceIds.map { id in
                (id, try Self.structureRevision(on: db, spaceId: id))
            })
        }
    }

    func saveStructureBatch(_ batch: StructureBatch, states: [(spaceId: UUID, state: SpaceTabState)]) throws {
        let ordered = states.sorted { $0.spaceId.uuidString < $1.spaceId.uuidString }
        let ids = Set(ordered.map(\.spaceId))
        guard !ids.isEmpty, ids.count == ordered.count, ids == Set(batch.revisions.keys) else {
            throw StructureWriteError.mismatchedSpaces
        }
        try dbPool.writeWithoutTransaction { db in
            let previousMode = try Int.fetchOne(db, sql: "PRAGMA synchronous") ?? 2
            try db.execute(sql: "PRAGMA synchronous = FULL")
            // If resetting fails, the connection stays in the safer (slower) mode.
            defer { try? db.execute(sql: "PRAGMA synchronous = \(previousMode)") }
            try db.inTransaction {
                if let undo = batch.undo {
                    try db.execute(sql: "UPDATE janisStructureBatches SET undone = 1 WHERE id = ? AND owner = ? AND undone = 0",
                                   arguments: [undo.id.uuidString, batch.owner])
                    guard db.changesCount == 1 else { throw StructureWriteError.undoConflict }
                }
                try db.execute(
                    sql: "INSERT INTO janisStructureBatches (id, owner, committedAt, archiveIds, undone, displacedArchives) VALUES (?, ?, ?, ?, ?, ?)",
                    arguments: [batch.id.uuidString, batch.owner, Date(), try JSONEncoder().encode(batch.archives.map(\.id)), batch.undo != nil,
                                try JSONEncoder().encode(batch.displacedArchives)]
                )
                for entry in ordered {
                    let revision = try Self.structureRevision(on: db, spaceId: entry.spaceId)
                    guard revision == batch.revisions[entry.spaceId] else {
                        throw StructureWriteError.staleSpace(entry.spaceId)
                    }
                    try db.execute(
                        sql: """
                        INSERT INTO janisStructureBatchSpaces (batchId, spaceId, previousState, previousRevision, committedState)
                        VALUES (?, ?, COALESCE(?, (SELECT state FROM spaceTabStates WHERE spaceId = ?)), ?, ?)
                        """,
                        arguments: [batch.id.uuidString, entry.spaceId.uuidString,
                                    try batch.previous[entry.spaceId].map { try SpaceTabStateCodec.encode($0) },
                                    entry.spaceId.uuidString, revision, try SpaceTabStateCodec.encode(entry.state)]
                    )
                }
                if !batch.archives.isEmpty {
                    try db.execute(sql: "INSERT INTO janisPendingArchives (payload) VALUES (?)",
                                   arguments: [try JSONEncoder().encode(batch.archives)])
                }
                if let undo = batch.undo, !undo.archiveIds.isEmpty {
                    try db.execute(sql: "INSERT INTO janisPendingArchives (payload, removals) VALUES (?, ?)",
                                   arguments: [try JSONEncoder().encode(undo.displacedArchives), try JSONEncoder().encode(undo.archiveIds)])
                }
                try Self.writeManyOn(db: db, states: ordered)
                for entry in ordered {
                    guard try Self.structureRevision(on: db, spaceId: entry.spaceId) == batch.revisions[entry.spaceId] else { continue }
                    try db.execute(sql: """
                        INSERT INTO janisStructureRevisions (spaceId, revision) VALUES (?, 1)
                        ON CONFLICT(spaceId) DO UPDATE SET revision = revision + 1
                        """, arguments: [entry.spaceId.uuidString])
                }
                return .commit
            }
        }
    }

    func pendingArchiveChanges() throws -> [(Int64, [TabArchive.Entry], Set<UUID>)] {
        try dbPool.read { db in
            try Row.fetchAll(db, sql: "SELECT sequence, payload, removals FROM janisPendingArchives ORDER BY sequence")
                .map { row in
                    let sequence: Int64 = row["sequence"]
                    let payload: Data = row["payload"]
                    let removals: Data? = row["removals"]
                    let ids = try removals.map { try JSONDecoder().decode(Set<UUID>.self, from: $0) } ?? []
                    return (sequence, try JSONDecoder().decode([TabArchive.Entry].self, from: payload), ids)
                }
        }
    }

    func deliverPendingArchives(_ deliver: ([TabArchive.Entry], Set<UUID>) throws -> Void) throws {
        for (sequence, entries, removals) in try pendingArchiveChanges() {
            try deliver(entries, removals)
            try dbPool.write { db in
                try db.execute(sql: "DELETE FROM janisPendingArchives WHERE sequence = ?", arguments: [sequence])
            }
        }
    }

    private static func structureRevision(on db: Database, spaceId: UUID) throws -> Int64 {
        try Int64.fetchOne(
            db, sql: "SELECT revision FROM janisStructureRevisions WHERE spaceId = ?", arguments: [spaceId.uuidString]
        ) ?? 0
    }

    /// Encodes and upserts `states` on an open writer connection, sync or async: encoding runs on the writer queue, never on the main actor.
    static func writeManyOn(db: Database, states: [(spaceId: UUID, state: SpaceTabState)]) throws {
        for (spaceId, state) in states {
            let repaired = SpaceTabStateRepair.repaired(state)
            let data = try SpaceTabStateCodec.encode(repaired)
            // An unchanged blob is left alone: no write, and the generation stays put.
            try db.execute(
                sql: """
                INSERT INTO spaceTabStates (spaceId, version, codec, state, updatedAt) VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(spaceId) DO UPDATE SET
                    version = excluded.version, codec = excluded.codec, state = excluded.state, updatedAt = excluded.updatedAt
                WHERE state IS NOT excluded.state
                """,
                arguments: [spaceId.uuidString, repaired.version, SpaceTabStateCodec.codec, data, Date()]
            )
            guard db.changesCount > 0 else { continue }
            db.afterNextTransaction(onCommit: { _ in writeGenerations.withLock { $0[spaceId, default: 0] += 1 } })
        }
    }

    func delete(spaceId: UUID) throws {
        try dbPool.write { db in
            try db.execute(
                sql: "DELETE FROM spaceTabStates WHERE spaceId = ?",
                arguments: [spaceId.uuidString]
            )
            db.afterNextTransaction(onCommit: { _ in Self.writeGenerations.withLock { $0[spaceId, default: 0] += 1 } })
        }
    }

    /// Drops every space's row but `spaceIds`'s, on an open writer connection.
    static func deleteAllOn(db: Database, exceptSpaces spaceIds: Set<UUID>) throws {
        try db.execute(
            sql: "DELETE FROM spaceTabStates WHERE spaceId NOT IN (\(databaseQuestionMarks(count: spaceIds.count)))",
            arguments: StatementArguments(spaceIds.map(\.uuidString))
        )
    }
}

/// The persisted row exists but cannot be read. Every case means the same thing to callers:
/// quarantine the row instead of restoring empty over it.
enum SpaceTabStateStoreError: Error, Equatable {
    case unsupportedCodec(String)
    case writtenByNewerVersion(Int)
    case undecodable(String)
}

extension SpaceTabStateStore {
    struct CheckpointSpace: Codable, Sendable {
        let id: UUID
        let state: SpaceTabState
        var metadata: Space?
    }

    func recoveryCheckpoint(for spaceId: UUID, now: Date = Date()) throws -> (state: SpaceTabState, date: Date)? {
        try dbPool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT state, createdAt FROM janisCheckpoints WHERE createdAt >= ? ORDER BY createdAt DESC
                """, arguments: [now.timeIntervalSince1970 - 172_800])
            for row in rows {
                let payload: Data = row["state"]
                guard let entries = try? JSONDecoder().decode([CheckpointSpace].self, from: payload),
                      let match = entries.first(where: { $0.id == spaceId && $0.metadata?.isPrivate != true }) else { continue }
                let timestamp: Double = row["createdAt"]
                return (match.state, Date(timeIntervalSince1970: timestamp))
            }
            return nil
        }
    }

    func saveCheckpoint(_ spaces: [CheckpointSpace], now: Date, automatic: Bool) throws -> UUID? {
        let time = now.timeIntervalSince1970
        let payload = try JSONEncoder().encode(spaces)
        return try dbPool.write { db in
            try db.execute(sql: "DELETE FROM janisCheckpoints WHERE createdAt < ?", arguments: [time - 172_800])
            if automatic, try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM janisCheckpoints WHERE createdAt > ?)",
                                           arguments: [time - 600]) == true { return nil }
            let id = UUID()
            try db.execute(sql: "INSERT INTO janisCheckpoints VALUES (?, ?, ?)", arguments: [id.uuidString, time, payload])
            return id
        }
    }

    func checkpoints(now: Date = Date()) throws -> [[String: String]] {
        try dbPool.read { db in
            try Row.fetchAll(db, sql: "SELECT id, createdAt FROM janisCheckpoints WHERE createdAt >= ? ORDER BY createdAt DESC",
                             arguments: [now.timeIntervalSince1970 - 172_800]).map { row in
                let time: Double = row["createdAt"]
                return ["checkpointId": row["id"], "date": Date(timeIntervalSince1970: time).ISO8601Format()]
            }
        }
    }

    func checkpoint(_ id: UUID, now: Date = Date()) throws -> [CheckpointSpace]? {
        try dbPool.read { db in
            let data = try Data.fetchOne(db, sql: "SELECT state FROM janisCheckpoints WHERE id = ? AND createdAt >= ?",
                                        arguments: [id.uuidString, now.timeIntervalSince1970 - 172_800])
            return try data.map { try JSONDecoder().decode([CheckpointSpace].self, from: $0) }
        }
    }
}
