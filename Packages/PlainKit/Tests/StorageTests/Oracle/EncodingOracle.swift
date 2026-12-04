import Foundation
import GRDB
import PlainSQLite
@testable import Storage

// The encoding oracle's machinery (docs/research/grdb-removal.md, step 1): the same values go
// through a frozen GRDB record (`OracleRecords.swift`) on one database and through the app's
// hand-written `StoredRecord` on another, then the stored cells are compared exactly (storage
// class, bits or bytes), and so are the records each side returns or reads back.
//
// Records cross the closures as JSON (`Sendable` data): the oracle copies and the app's records
// share their Codable keys, so one sample serves both sides, and equal JSON is an equal record.
// Frozen with the oracle. Step 3 deletes it with GRDB.

/// One stored cell, exactly: its storage class plus its integer, its bits (REAL) or its bytes in
/// hex (TEXT, BLOB).
enum OracleCell: Equatable, CustomStringConvertible {
    case null
    case integer(Int64)
    case real(UInt64)
    case text(String)
    case blob(String)

    var description: String {
        switch self {
        case .null: "NULL"
        case .integer(let value): "INTEGER \(value)"
        case .real(let bits): "REAL \(Double(bitPattern: bits)) (0x\(String(bits, radix: 16)))"
        case .text(let hex): "TEXT x'\(hex)'"
        case .blob(let hex): "BLOB x'\(hex)'"
        }
    }
}

/// One side of the oracle: a fresh database file that Plain's migrator made (`AppDatabase`), and
/// a GRDB queue of the oracle's own on the same file (plan, step 1: "a separate GRDB
/// connection"). The queue registers `plain_sync_tracking` as the app does, with tracking off, so
/// the sync triggers write nothing, as on a fresh `AppDatabase`. The folder goes with the side.
final class OracleDatabase: Sendable {
    let app: AppDatabase
    let queue: DatabaseQueue
    private let folder: URL

    init() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "plain-oracle-\(UUID().uuidString)", directoryHint: .isDirectory)
        self.folder = folder
        do {
            let path = folder.appending(path: "Plain.sqlite")
            app = try await AppDatabase.openWithoutBackgroundWork(at: path, tabStateDirectory: folder.appending(path: "TabState"))
            var configuration = Configuration()
            configuration.prepareDatabase { db in
                db.add(function: DatabaseFunction("plain_sync_tracking", argumentCount: 0, pure: false) { _ in false })
            }
            queue = try DatabaseQueue(path: path.path, configuration: configuration)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }
}

enum EncodingOracle {
    static func json<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    static func samples<T: Encodable>(_ values: [T]) throws -> [Data] {
        try values.map { try JSONEncoder().encode($0) }
    }

    private static func quoted(_ name: String) -> String {
        "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// Every row of `table`, in rowid order, every column exactly.
    static func dump(_ database: OracleDatabase, table: String) async throws -> [[OracleCell]] {
        try await database.queue.read { db in
            let columns = try db.columns(in: table).map(\.name)
            let select = columns.map { "typeof(\(quoted($0))), hex(\(quoted($0))), \(quoted($0))" }.joined(separator: ", ")
            return try GRDB.Row.fetchAll(db, sql: "SELECT \(select) FROM \(quoted(table)) ORDER BY rowid").map { row in
                stride(from: 0, to: row.count, by: 3).map { index -> OracleCell in
                    let type: String = row[index]
                    let hex: String = row[index + 1]
                    switch type {
                    case "integer": return .integer(row[index + 2])
                    case "real": return .real((row[index + 2] as Double).bitPattern)
                    case "text": return .text(hex)
                    case "blob": return .blob(hex)
                    default: return .null
                    }
                }
            }
        }
    }

    // MARK: Writes

    /// Runs `operation` on each sample through GRDB's record, in one write; per sample, the
    /// record afterwards as JSON, or "error" when the operation threw.
    static func writeOracle<O: MutablePersistableRecord & Codable>(
        _: O.Type, _ samples: [Data], into database: OracleDatabase,
        _ operation: @escaping @Sendable (inout O, GRDB.Database) throws -> Void
    ) async throws -> [String] {
        try await database.queue.write { db in
            try samples.map { data in
                var record = try JSONDecoder().decode(O.self, from: data)
                do { try operation(&record, db) } catch { return "error" }
                return try json(record)
            }
        }
    }

    /// The same through the app's `StoredRecord`, on the PlainSQLite writer.
    static func writeStored<S: StoredRecord & Codable>(
        _: S.Type, _ samples: [Data], into database: OracleDatabase,
        _ operation: @escaping @Sendable (inout S, PlainSQLite.Database) throws -> Void
    ) async throws -> [String] {
        try await database.app.writer.write { db in
            try samples.map { data in
                var record = try JSONDecoder().decode(S.self, from: data)
                do { try operation(&record, db) } catch { return "error" }
                return try json(record)
            }
        }
    }

    // MARK: Reads

    /// Each row of `table` decoded by GRDB's record, in rowid order: JSON, or "error".
    static func readOracle<O: FetchableRecord & Encodable>(_: O.Type, table: String, from database: OracleDatabase) async throws -> [String] {
        try await database.queue.read { db in
            let rowIDs = try Int64.fetchAll(db, sql: "SELECT rowid FROM \(quoted(table)) ORDER BY rowid")
            return rowIDs.map { rowID in
                do {
                    guard let record = try O.fetchOne(db, sql: "SELECT * FROM \(quoted(table)) WHERE rowid = ?", arguments: [rowID])
                    else { return "missing" }
                    return try json(record)
                } catch {
                    return "error"
                }
            }
        }
    }

    /// The same through the app's `StoredRecord` (its projection), on the PlainSQLite writer.
    static func readStored<S: StoredRecord & Encodable & SendableMetatype>(_: S.Type, from database: OracleDatabase) async throws -> [String] {
        try await database.app.writer.read { db in
            let table = quoted(S.table.name)
            let rowIDs = try Int64.fetchAll(db, sql: "SELECT rowid FROM \(table) ORDER BY rowid")
            return rowIDs.map { rowID in
                do {
                    guard let record = try S.fetchOne(
                        db, sql: "SELECT \(S.table.projection) FROM \(table) WHERE rowid = ?", arguments: [rowID]
                    ) else { return "missing" }
                    return try json(record)
                } catch {
                    return "error"
                }
            }
        }
    }
}
