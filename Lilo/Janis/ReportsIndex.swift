import Foundation
import SQLite3

struct ReportsIndex: Sendable {
    enum Failure: String, Error {
        case busy, conflict
        case notFound = "not_found"

        var nextStep: String {
            switch self {
            case .busy: "Retry the comment with the same operation ID."
            case .conflict: "Neue Fassung laden."
            case .notFound: "Choose an available report."
            }
        }
    }

    var url = URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent("Library/Application Support/Reports/index.sqlite")
    var timeout: Int32 = 750

    enum Value {
        case text(String), integer(Int64), number(Double)
    }

    @safe
    struct Connection: ~Copyable {
        fileprivate let pointer: OpaquePointer
    }

    @safe
    struct Row: ~Copyable {
        fileprivate let pointer: OpaquePointer

        func double(_ column: Int32) -> Double {
            unsafe sqlite3_column_double(pointer, column)
        }

        func integer(_ column: Int32) -> Int64 {
            unsafe sqlite3_column_int64(pointer, column)
        }

        func optionalDouble(_ column: Int32) -> Double? {
            unsafe sqlite3_column_type(pointer, column) == SQLITE_NULL ? nil : double(column)
        }
    }

    func access<T>(writing: Bool = false, _ body: (borrowing Connection) throws -> T) throws -> T {
        var handle: OpaquePointer?
        // A checkpointed WAL index may have no sidecars. Apple SQLite needs a
        // read-write handle to initialize them, even for a query-only transaction.
        let code = unsafe sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE, nil)
        defer { if let connection = unsafe handle { _ = unsafe sqlite3_close(connection) } }
        if code == SQLITE_CANTOPEN { throw Failure.notFound }
        try Self.check(code)
        guard let pointer = unsafe handle else { throw Failure.conflict }
        try Self.check(unsafe sqlite3_busy_timeout(pointer, timeout))
        let connection = unsafe Connection(pointer: pointer)
        if !writing { try Self.run(connection, "PRAGMA query_only=ON") }
        try Self.run(connection, writing ? "BEGIN IMMEDIATE" : "BEGIN")
        do {
            let result = try body(connection)
            try Self.run(connection, "COMMIT")
            return result
        } catch {
            try? Self.run(connection, "ROLLBACK")
            throw error
        }
    }

    static func check(_ code: Int32, expected: Int32 = SQLITE_OK) throws {
        guard code != expected else { return }
        if code & 255 == SQLITE_BUSY || code & 255 == SQLITE_LOCKED { throw Failure.busy }
        throw Failure.conflict
    }

    static func rows<T>(
        _ db: borrowing Connection, _ sql: String, _ values: [Value] = [], read: (borrowing Row) -> T
    ) throws -> [T] {
        var statement: OpaquePointer?
        let code = unsafe sqlite3_prepare_v2(db.pointer, sql, -1, &statement, nil)
        defer { if let statement = unsafe statement { _ = unsafe sqlite3_finalize(statement) } }
        try check(code)
        guard let statement = unsafe statement else { throw Failure.conflict }
        for (index, value) in values.enumerated() {
            let parameter = Int32(index + 1)
            switch value {
            case .text(let string):
                let transient = unsafe unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                try check(unsafe sqlite3_bind_text(statement, parameter, string, Int32(string.utf8.count), transient))
            case .integer(let integer):
                try check(unsafe sqlite3_bind_int64(statement, parameter, integer))
            case .number(let number):
                try check(unsafe sqlite3_bind_double(statement, parameter, number))
            }
        }
        var result: [T] = []
        while true {
            let next = unsafe sqlite3_step(statement)
            if next == SQLITE_DONE { return result }
            try check(next, expected: SQLITE_ROW)
            result.append(read(unsafe Row(pointer: statement)))
        }
    }

    static func run(_ db: borrowing Connection, _ sql: String, _ values: [Value] = []) throws {
        _ = try rows(db, sql, values) { _ in () }
    }

    static func string(_ row: borrowing Row, _ column: Int32) -> String {
        guard let bytes = unsafe sqlite3_column_text(row.pointer, column) else { return "" }
        return unsafe (String(bytes: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(row.pointer, column))), encoding: .utf8) ?? "")
    }

    private static func requireReport(_ db: borrowing Connection, path: String) throws {
        let exists = try rows(db, "SELECT 1 FROM docs WHERE path=? UNION SELECT 1 FROM versions WHERE path=?", [.text(path), .text(path)]) { _ in true }
        guard !exists.isEmpty else { throw Failure.notFound }
    }

    func mark(_ status: Status, path: String, now: Date = .now, approved: Entry? = nil, reference: ReportsDocument.Reference? = nil) throws {
        let column = status.rawValue
        try access(writing: true) { db in
            try verifyApproved(approved, db: db)
            if let reference { try verifyWriteTarget(reference, path: path, db: db) }
            try Self.requireReport(db, path: path)
            try Self.run(db, """
                INSERT INTO state(path, \(column)) VALUES(?,?)
                ON CONFLICT(path) DO UPDATE SET \(column)=excluded.\(column)
                """, [.text(path), .number(now.timeIntervalSince1970)])
        }
    }

    enum Status: String { case opened, done }

    func comment(path: String, page: Int64 = 1, body: String, operation: Int64, approved: Entry? = nil, reference: ReportsDocument.Reference? = nil) throws {
        guard operation < 0, page > 0, !body.contains("\0"), !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Failure.conflict
        }
        try access(writing: true) { db in
            // The NUL suffix is hidden by Reports.app's SQLite C-string reader.
            // SQLite still stores every byte and allocates an independent comment row ID.
            let marker = "\0lilo-operation:\(operation)"
            let storedBody = body + marker
            let existing = try Self.rows(db, """
                SELECT path,page,body FROM comments WHERE substr(CAST(body AS BLOB), -?)=CAST(? AS BLOB)
                """, [.integer(Int64(marker.utf8.count)), .text(marker)]) { row in
                Self.string(row, 0) == path && row.integer(1) == page && Self.string(row, 2) == storedBody
            }
            if let matches = existing.first {
                guard matches else { throw Failure.conflict }
                return
            }
            try verifyApproved(approved, db: db)
            if let reference { try verifyWriteTarget(reference, path: path, db: db) }
            try Self.requireReport(db, path: path)
            try Self.run(db, "INSERT INTO comments(path,page,body,created) VALUES(?,?,?,?)",
                         [.text(path), .integer(page), .text(storedBody), .number(Date.now.timeIntervalSince1970)])
        }
    }
}

extension ReportsIndex {
    struct Entry: Sendable, Equatable {
        let path: String
        let date: Double
        let title: String
        let pages: Int
        let hash: String

        var key: String { hash.isEmpty ? "path:" + path : hash }
        var isPDF: Bool { path.lowercased().hasSuffix(".pdf") }

        func precedes(_ other: Entry) -> Bool {
            (date, path.unicodeScalars.count) < (other.date, other.path.unicodeScalars.count)
        }
    }

    struct Family: Sendable {
        let id: String
        let current: Entry
        let date: Double
        let paths: [String]
        let versions: Int
        let entries: [Entry]
        let opened: Double
        let done: Double?
        let status: String
        let comments: Int

        func status(at date: Double) -> String {
            done.map { $0 >= date } == true ? "done" : (opened < date ? "unread" : "read")
        }

        var reference: ReportsDocument.Reference {
            .init(id: id, path: current.path, version: current.hash)
        }
    }

    struct Hit: Sendable {
        let family: Family
        let snippet: String

        var json: [String: Any] {
            let (project, subproject) = ReportsIndex.project(path: family.current.path)
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "dd.MM.yyyy HH:mm"
            return [
                "id": family.id, "path": family.current.path, "title": family.current.title,
                "project": project, "subproject": subproject.map { $0 as Any } ?? NSNull(), "status": family.status,
                "pages": family.current.pages, "versions": family.versions, "comments": family.comments,
                "date": formatter.string(from: Date(timeIntervalSince1970: family.date)), "snippet": snippet
            ]
        }
    }

    func search(_ query: String, limit: Int = 15, baseline: Double? = nil) throws -> [Hit] {
        let terms = query.split(whereSeparator: \.isWhitespace)
            .map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"*" }.joined(separator: " ")
        guard !terms.isEmpty, limit != 0 else { return [] }
        return try access { db in
            // Match reports.py cmd_search, including its limit before collapsing aliases.
            let hits = try Self.rows(db, """
                SELECT path, snippet(fts, -1, '«', '»', '…', 14)
                FROM fts WHERE fts MATCH ? ORDER BY rank LIMIT 300
                """, [.text(terms)]) { (Self.string($0, 0), Self.string($0, 1)) }
            guard !hits.isEmpty else { return [] }
            let families = try families(db, baseline: baseline)
            var byPath: [String: Family] = [:]
            for family in families {
                for path in family.paths { byPath[path] = family }
            }
            var seen: Set<String> = []
            let results = hits.compactMap { path, snippet -> Hit? in
                guard let family = byPath[path], seen.insert(family.id).inserted else { return nil }
                return Hit(family: family, snippet: snippet.split(whereSeparator: \.isWhitespace).joined(separator: " "))
            }
            return Array(results.prefix(limit < 0 ? max(0, results.count + limit) : limit))
        }
    }

    func resolveDocument(id: String) throws -> ReportsDocument {
        let family = try family(id: id)
        return try document(path: family.current.path, preferredFamily: family.id)
    }

    private func verifyApproved(_ entry: Entry?, db: borrowing Connection) throws {
        guard let entry else { return }
        guard try families(db).contains(where: { $0.current == entry }) else { throw Failure.conflict }
        let file = URL(fileURLWithPath: entry.path)
        if Self.isFile(file), !Self.matchesVersion(file, hash: entry.hash) { throw Failure.conflict }
    }

    private func verifyWriteTarget(_ reference: ReportsDocument.Reference, path: String, db: borrowing Connection) throws {
        guard reference.path == path,
              let family = try families(db).first(where: { $0.id == reference.id }),
              family.current.hash == reference.version,
              family.paths.contains(path) else { throw Failure.conflict }
        let document = try document(path: path, reference: reference, db: db)
        let file = URL(fileURLWithPath: path)
        guard document.file.path == path || (document.snapshot && !Self.isFile(file)) else { throw Failure.conflict }
    }

    func family(id: String) throws -> Family {
        try access { db in
            guard let family = try families(db).first(where: { $0.id == id }) else { throw Failure.notFound }
            return family
        }
    }

    func families(_ db: borrowing Connection, baseline: Double? = nil) throws -> [Family] {
        let read: (borrowing Row) -> Entry = { row in
            Entry(path: Self.string(row, 0), date: row.double(1), title: Self.string(row, 2),
                  pages: Int(row.integer(3)), hash: Self.string(row, 4))
        }
        let current = try Self.rows(db, "SELECT path,mtime,title,pages,hash FROM docs WHERE shown=1", read: read)
        let history = try Self.rows(db, "SELECT path,mtime,title,pages,hash FROM versions", read: read)
        let pdfs = current.filter(\.isPDF)
        let pdfDirs = Set(pdfs.map { ($0.path as NSString).deletingLastPathComponent })
        let pdfFamilies = Set(pdfs.map { Self.reportID(path: $0.path) })
        let visible: (Entry) -> Bool = { entry in
            entry.isPDF || (!pdfDirs.contains((entry.path as NSString).deletingLastPathComponent)
                            && !pdfFamilies.contains(Self.reportID(path: entry.path)))
        }
        let live = Dictionary(current.filter(visible).map { ($0.key, $0) }, uniquingKeysWith: Self.earlier)
        let indexed = (history + current).filter(visible)
        let copies = Dictionary(grouping: indexed, by: \.key)
        var seen: Set<String> = []
        let keys = indexed.map(\.key).filter { seen.insert($0).inserted }
        let first = Dictionary(indexed.map { ($0.key, $0) }, uniquingKeysWith: Self.earlier)
        let familyIDs = first.mapValues { Self.reportID(path: (live[$0.key] ?? $0).path) }
        let groups = Dictionary(grouping: keys) { familyIDs[$0, default: ""] }
        let states = try Self.rows(db, "SELECT path,opened,done FROM state") { row in
            (Self.string(row, 0), (row.optionalDouble(1),
                                  row.optionalDouble(2)))
        }
        let counts = try Self.rows(db, "SELECT path,count(*) FROM comments GROUP BY path") {
            (Self.string($0, 0), Int($0.integer(1)))
        }
        let stateByPath = Dictionary(uniqueKeysWithValues: states)
        let countByPath = Dictionary(uniqueKeysWithValues: counts)
        let base = baseline ?? UserDefaults(suiteName: "local.reports.viewer")?.double(forKey: "baseline") ?? 0
        seen.removeAll()
        return keys.compactMap { key -> Family? in
            guard let id = familyIDs[key], seen.insert(id).inserted, let familyKeys = groups[id] else { return nil }
            let entries = familyKeys.compactMap { key -> Entry? in
                guard let earliest = first[key] else { return nil }
                let item = live[key] ?? earliest
                return Entry(path: item.path, date: earliest.date, title: item.title, pages: item.pages, hash: item.hash)
            }.sorted { $0.date > $1.date }
            let saved = entries.filter { snapshotURL($0.hash).map(Self.isFile) == true }
            guard let entry = entries.first(where: { live[$0.key] != nil }) ?? saved.first else { return nil }
            let paths = Set(familyKeys.flatMap { copies[$0, default: []].map(\.path) }).sorted()
            let done = paths.compactMap { stateByPath[$0]?.1 }.max()
            let latestOpened = paths.compactMap { stateByPath[$0]?.0 }.max() ?? 0
            let opened = latestOpened == 0 ? base : latestOpened
            let status = done.map { $0 >= entry.date } == true ? "done" : (opened < entry.date ? "unread" : "read")
            let versionCount = entries.filter { live[$0.key] != nil || snapshotURL($0.hash).map(Self.isFile) == true }.count
            return .init(id: id, current: entry, date: entry.date, paths: paths, versions: versionCount,
                         entries: entries, opened: opened, done: done, status: status,
                         comments: paths.reduce(0) { $0 + countByPath[$1, default: 0] })
        }.sorted { $0.date > $1.date }
    }

    private static func earlier(_ first: Entry, _ second: Entry) -> Entry {
        second.precedes(first) ? second : first
    }
}
