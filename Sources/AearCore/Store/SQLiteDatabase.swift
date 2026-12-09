import Foundation
import SQLite3

/// An error reported by the SQLite library, with the message it gave.
struct SQLiteError: Error, LocalizedError {
    let operation: String
    let code: Int32
    let message: String

    var errorDescription: String? { "\(operation)失败（SQLite \(code)）：\(message)" }
}

/// A value bound to a statement or read from a column.
enum SQLValue: Equatable, Sendable {
    case null
    case integer(Int64)
    case real(Double)
    case text(String)
    case blob(Data)
}

/// One prepared statement. Rows are read with `step()`, one call per row.
final class SQLiteStatement {
    /// Tells SQLite to copy the text or blob it is given instead of assuming it stays alive.
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private let handle: OpaquePointer
    private let db: OpaquePointer
    private let sql: String

    init(db: OpaquePointer, sql: String, values: [SQLValue]) throws {
        var handle: OpaquePointer?
        let code = sqlite3_prepare_v2(db, sql, -1, &handle, nil)
        guard code == SQLITE_OK, let handle else {
            throw SQLiteError(operation: "准备语句", code: code, message: String(cString: sqlite3_errmsg(db)))
        }
        self.handle = handle
        self.db = db
        self.sql = sql
        let expected = Int(sqlite3_bind_parameter_count(handle))
        guard expected == values.count else {
            sqlite3_finalize(handle)
            throw SQLiteError(operation: "绑定参数", code: 0, message: "「\(sql)」需要 \(expected) 个参数，收到 \(values.count) 个")
        }
        for (offset, value) in values.enumerated() {
            bind(value, at: Int32(offset + 1))
        }
    }

    deinit {
        sqlite3_finalize(handle)
    }

    /// True when a row is available, false when the statement is finished.
    func step() throws -> Bool {
        let code = sqlite3_step(handle)
        switch code {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default:
            throw SQLiteError(operation: "执行「\(sql.prefix(40))」", code: code, message: String(cString: sqlite3_errmsg(db)))
        }
    }

    func integer(_ index: Int32) -> Int64 {
        sqlite3_column_int64(handle, index)
    }

    func real(_ index: Int32) -> Double {
        sqlite3_column_double(handle, index)
    }

    func text(_ index: Int32) -> String {
        guard let pointer = sqlite3_column_text(handle, index) else { return "" }
        return String(cString: pointer)
    }

    func blob(_ index: Int32) -> Data {
        let count = Int(sqlite3_column_bytes(handle, index))
        guard count > 0, let pointer = sqlite3_column_blob(handle, index) else { return Data() }
        return Data(bytes: pointer, count: count)
    }

    func isNull(_ index: Int32) -> Bool {
        sqlite3_column_type(handle, index) == SQLITE_NULL
    }

    private func bind(_ value: SQLValue, at index: Int32) {
        switch value {
        case .null:
            sqlite3_bind_null(handle, index)
        case .integer(let number):
            sqlite3_bind_int64(handle, index, number)
        case .real(let number):
            sqlite3_bind_double(handle, index, number)
        case .text(let text):
            sqlite3_bind_text(handle, index, text, -1, Self.transient)
        case .blob(let data):
            _ = data.withUnsafeBytes { bytes in
                sqlite3_bind_blob(handle, index, bytes.baseAddress, Int32(data.count), Self.transient)
            }
        }
    }
}

/// One connection pair (write + WAL read) to a database file.
/// Writes and in-transaction reads serialize on `writeLock`, while out-of-transaction reads run concurrently on `readHandle`.
final class SQLiteDatabase {
    private let handle: OpaquePointer
    private let readHandle: OpaquePointer?
    private let writeLock = NSRecursiveLock()
    private let readLock = NSRecursiveLock()
    private lazy var txThreadKey = "aear.sqlite.inTx.\(ObjectIdentifier(self))"

    init(url: URL) throws {
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        var handle: OpaquePointer?
        let code = sqlite3_open_v2(url.path, &handle, flags, nil)
        guard code == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "无法打开数据库"
            if let handle { sqlite3_close(handle) }
            throw SQLiteError(operation: "打开数据库", code: code, message: message)
        }
        self.handle = handle
        sqlite3_busy_timeout(handle, 5_000)
        // WAL keeps concurrent reads working without blocking on background writes.
        do {
            let wal = try SQLiteStatement(db: handle, sql: "PRAGMA journal_mode=WAL", values: [])
            _ = try wal.step()
            let sync = try SQLiteStatement(db: handle, sql: "PRAGMA synchronous=NORMAL", values: [])
            _ = try sync.step()
        } catch {
            sqlite3_close(handle)
            throw error
        }

        if url.isFileURL, url.path != ":memory:" {
            var roHandle: OpaquePointer?
            let roCode = sqlite3_open_v2(url.path, &roHandle, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil)
            if roCode == SQLITE_OK, let roHandle {
                sqlite3_busy_timeout(roHandle, 5_000)
                self.readHandle = roHandle
            } else {
                if let roHandle { sqlite3_close(roHandle) }
                self.readHandle = nil
            }
        } else {
            self.readHandle = nil
        }
    }

    deinit {
        if let readHandle {
            sqlite3_close(readHandle)
        }
        sqlite3_close(handle)
    }

    /// Row id of the last insert made through this connection.
    private(set) var lastInsertRowID: Int64 = 0
    /// Rows changed by the last insert, update or delete.
    private(set) var changes = 0

    func execute(_ sql: String, _ values: [SQLValue] = []) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        let statement = try SQLiteStatement(db: handle, sql: sql, values: values)
        _ = try statement.step()
        lastInsertRowID = sqlite3_last_insert_rowid(handle)
        changes = Int(sqlite3_changes(handle))
    }

    func query<T>(_ sql: String, _ values: [SQLValue] = [], _ row: (SQLiteStatement) throws -> T) throws -> [T] {
        let inTransaction = (Thread.current.threadDictionary[txThreadKey] as? Bool) == true
        if !inTransaction, let ro = readHandle {
            readLock.lock()
            defer { readLock.unlock() }
            let statement = try SQLiteStatement(db: ro, sql: sql, values: values)
            var rows: [T] = []
            while try statement.step() {
                rows.append(try row(statement))
            }
            return rows
        }

        writeLock.lock()
        defer { writeLock.unlock() }
        let statement = try SQLiteStatement(db: handle, sql: sql, values: values)
        var rows: [T] = []
        while try statement.step() {
            rows.append(try row(statement))
        }
        return rows
    }

    /// Runs `body` as one transaction; nothing is kept when it throws.
    func transaction(_ body: () throws -> Void) throws {
        writeLock.lock()
        let wasInTx = (Thread.current.threadDictionary[txThreadKey] as? Bool) == true
        Thread.current.threadDictionary[txThreadKey] = true
        defer {
            if !wasInTx {
                Thread.current.threadDictionary.removeObject(forKey: txThreadKey)
            }
            writeLock.unlock()
        }
        if wasInTx {
            try body()
            return
        }
        // Taking the write lock up front means a later write cannot fail with "database is busy".
        let begin = try SQLiteStatement(db: handle, sql: "BEGIN IMMEDIATE", values: [])
        _ = try begin.step()
        do {
            try body()
            let commit = try SQLiteStatement(db: handle, sql: "COMMIT", values: [])
            _ = try commit.step()
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }
}
