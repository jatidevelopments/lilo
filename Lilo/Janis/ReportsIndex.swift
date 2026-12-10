import Foundation
import SQLite3

struct ReportsIndex: Sendable {
    enum Failure: String, Error {
        case busy, conflict
        case notFound = "not_found"

        var nextStep: String {
            switch self {
            case .busy: "Retry the comment with the same operation ID."
            case .conflict: "Reload the report."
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

    func access<T>(writing: Bool = false, _ body: (OpaquePointer) throws -> T) throws -> T {
        var connection: OpaquePointer?
        let code = unsafe sqlite3_open_v2(url.path, &connection, writing ? SQLITE_OPEN_READWRITE : SQLITE_OPEN_READONLY, nil)
        defer { if let connection { _ = unsafe sqlite3_close(connection) } }
        if code == SQLITE_CANTOPEN { throw Failure.notFound }
        try Self.check(code)
        guard let connection else { throw Failure.conflict }
        try Self.check(unsafe sqlite3_busy_timeout(connection, timeout))
        if writing { try Self.run(connection, "BEGIN IMMEDIATE") }
        do {
            let result = try body(connection)
            if writing { try Self.run(connection, "COMMIT") }
            return result
        } catch {
            if writing { try? Self.run(connection, "ROLLBACK") }
            throw error
        }
    }

    static func check(_ code: Int32, expected: Int32 = SQLITE_OK) throws {
        guard code != expected else { return }
        if code & 255 == SQLITE_BUSY || code & 255 == SQLITE_LOCKED { throw Failure.busy }
        throw Failure.conflict
    }

    static func rows<T>(
        _ db: OpaquePointer, _ sql: String, _ values: [Value] = [], read: (OpaquePointer) -> T
    ) throws -> [T] {
        var statement: OpaquePointer?
        let code = unsafe sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        defer { if let statement { _ = unsafe sqlite3_finalize(statement) } }
        try check(code)
        guard let statement else { throw Failure.conflict }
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
            result.append(read(statement))
        }
    }

    static func run(_ db: OpaquePointer, _ sql: String, _ values: [Value] = []) throws {
        _ = try rows(db, sql, values) { _ in () }
    }

    static func string(_ row: OpaquePointer, _ column: Int32) -> String {
        guard let bytes = unsafe sqlite3_column_text(row, column) else { return "" }
        return unsafe String(decoding: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(row, column))), as: UTF8.self)
    }

    private static func requireReport(_ db: OpaquePointer, path: String) throws {
        let exists = try rows(db, "SELECT 1 FROM docs WHERE path=? UNION SELECT 1 FROM versions WHERE path=?", [.text(path), .text(path)]) { _ in true }
        guard !exists.isEmpty else { throw Failure.notFound }
    }

    func mark(_ status: Status, path: String, now: Date = .now) throws {
        let column = status.rawValue
        try access(writing: true) { db in
            try Self.requireReport(db, path: path)
            try Self.run(db, """
                INSERT INTO state(path, \(column)) VALUES(?,?)
                ON CONFLICT(path) DO UPDATE SET \(column)=excluded.\(column)
                """, [.text(path), .number(now.timeIntervalSince1970)])
        }
    }

    enum Status: String { case opened, done }

    func comment(path: String, page: Int64 = 1, body: String, operation: Int64) throws {
        guard operation < 0, page > 0, !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Failure.conflict
        }
        try access(writing: true) { db in
            let existing = try Self.rows(db, "SELECT path,page,body FROM comments WHERE id=?", [.integer(operation)]) { row in
                Self.string(row, 0) == path && (unsafe sqlite3_column_int64(row, 1)) == page && Self.string(row, 2) == body
            }
            if let matches = existing.first {
                guard matches else { throw Failure.conflict }
                return
            }
            try Self.requireReport(db, path: path)
            try Self.run(db, "INSERT INTO comments(id,path,page,body,created) VALUES(?,?,?,?,?)",
                         [.integer(operation), .text(path), .integer(page), .text(body), .number(Date.now.timeIntervalSince1970)])
        }
    }
}
