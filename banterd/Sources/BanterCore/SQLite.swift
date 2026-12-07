#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif
import Foundation

public struct SQLiteError: Error, CustomStringConvertible {
    public let code: Int32
    public let message: String
    public var description: String { "sqlite \(code): \(message)" }
}

private let SQLITE_TRANSIENT_PTR = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// A value bound to or read from a statement.
public enum SQLValue: Equatable {
    case null
    case int(Int64)
    case double(Double)
    case text(String)
    case blob(Data)
}

/// One row, by column name.
public struct Row {
    let columns: [String: Int]
    let values: [SQLValue]

    public subscript(_ name: String) -> SQLValue {
        guard let i = columns[name] else { return .null }
        return values[i]
    }

    public func int(_ name: String) -> Int64? {
        switch self[name] {
        case .int(let v): return v
        case .double(let d): return Int64(d)
        case .text(let s): return Int64(s)
        default: return nil
        }
    }

    public func string(_ name: String) -> String? {
        switch self[name] {
        case .text(let s): return s
        case .int(let v): return String(v)
        case .blob(let d): return String(data: d, encoding: .utf8)
        default: return nil
        }
    }

    public func data(_ name: String) -> Data? {
        switch self[name] {
        case .blob(let d): return d
        case .text(let s): return Data(s.utf8)
        default: return nil
        }
    }

    public func bool(_ name: String) -> Bool { (int(name) ?? 0) != 0 }
}

/// A small SQLite connection. Banter only ever opens Apple's databases read-only.
public final class SQLiteDB {
    let handle: OpaquePointer
    public let path: String

    /// Opens read-only. WAL databases stay WAL: SQLite reads the -wal file through the shared
    /// memory index, so rows Messages has written but not checkpointed are visible.
    public init(readOnlyPath path: String) throws {
        self.path = path
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        let rc = sqlite3_open_v2(path, &db, flags, nil)
        guard rc == SQLITE_OK, let db else {
            let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            if let db { sqlite3_close(db) }
            throw SQLiteError(code: rc, message: msg)
        }
        handle = db
        sqlite3_busy_timeout(db, 2000)
    }

    /// Opens a database file as an immutable snapshot: SQLite reads only the main file, takes no
    /// locks and touches no -wal or -shm. For a store whose owner isn't running.
    public init(immutablePath path: String) throws {
        self.path = path
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "?#%")
        let uri = "file:" + (path.addingPercentEncoding(withAllowedCharacters: allowed) ?? path) + "?immutable=1"
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_URI, nil)
        guard rc == SQLITE_OK, let db else {
            let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            if let db { sqlite3_close(db) }
            throw SQLiteError(code: rc, message: msg)
        }
        handle = db
    }

    /// Opens read-write; used only by tests to build fixture databases.
    public init(createAt path: String) throws {
        self.path = path
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, nil)
        guard rc == SQLITE_OK, let db else {
            throw SQLiteError(code: rc, message: "create failed")
        }
        handle = db
        sqlite3_busy_timeout(db, 2000)
    }

    deinit { sqlite3_close_v2(handle) }

    public func execute(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &err)
        if rc != SQLITE_OK {
            let msg = err.map { String(cString: $0) } ?? "exec failed"
            sqlite3_free(err)
            throw SQLiteError(code: rc, message: msg)
        }
    }

    public func query(_ sql: String, _ params: [SQLValue] = []) throws -> [Row] {
        var rows: [Row] = []
        try each(sql, params) { rows.append($0); return true }
        return rows
    }

    /// Streams rows; return false from the closure to stop early.
    public func each(_ sql: String, _ params: [SQLValue] = [], _ body: (Row) throws -> Bool) throws {
        var stmt: OpaquePointer?
        var rc = sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else {
            throw SQLiteError(code: rc, message: String(cString: sqlite3_errmsg(handle)))
        }
        defer { sqlite3_finalize(stmt) }
        for (i, p) in params.enumerated() {
            let idx = Int32(i + 1)
            switch p {
            case .null: sqlite3_bind_null(stmt, idx)
            case .int(let v): sqlite3_bind_int64(stmt, idx, v)
            case .double(let d): sqlite3_bind_double(stmt, idx, d)
            case .text(let s): sqlite3_bind_text(stmt, idx, s, -1, SQLITE_TRANSIENT_PTR)
            case .blob(let d):
                _ = d.withUnsafeBytes { buf in
                    sqlite3_bind_blob(stmt, idx, buf.baseAddress, Int32(d.count), SQLITE_TRANSIENT_PTR)
                }
            }
        }
        let n = sqlite3_column_count(stmt)
        var columns: [String: Int] = [:]
        for i in 0..<n {
            columns[String(cString: sqlite3_column_name(stmt, i))] = Int(i)
        }
        while true {
            rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else {
                throw SQLiteError(code: rc, message: String(cString: sqlite3_errmsg(handle)))
            }
            var values: [SQLValue] = []
            values.reserveCapacity(Int(n))
            for i in 0..<n {
                switch sqlite3_column_type(stmt, i) {
                case SQLITE_INTEGER: values.append(.int(sqlite3_column_int64(stmt, i)))
                case SQLITE_FLOAT: values.append(.double(sqlite3_column_double(stmt, i)))
                case SQLITE_TEXT:
                    values.append(.text(String(cString: sqlite3_column_text(stmt, i))))
                case SQLITE_BLOB:
                    let len = Int(sqlite3_column_bytes(stmt, i))
                    if len > 0, let p = sqlite3_column_blob(stmt, i) {
                        values.append(.blob(Data(bytes: p, count: len)))
                    } else {
                        values.append(.blob(Data()))
                    }
                default: values.append(.null)
                }
            }
            if try !body(Row(columns: columns, values: values)) { break }
        }
    }

    public func scalarInt(_ sql: String, _ params: [SQLValue] = []) throws -> Int64? {
        guard let row = try query(sql, params).first, let v = row.values.first else { return nil }
        if case .int(let i) = v { return i }
        return nil
    }

    /// Changes whenever another connection commits to the database (including into the WAL).
    public func dataVersion() throws -> Int64 {
        try scalarInt("PRAGMA data_version") ?? 0
    }

    public func tableColumns(_ table: String) -> Set<String> {
        let rows = (try? query("PRAGMA table_info(\(table))")) ?? []
        return Set(rows.compactMap { $0.string("name") })
    }
}
