import Foundation
@testable import PlainSQLite
import Testing

/// Lane K: the tap is process-wide, so its differential test lives in the serialized suite.
extension BindingTapTests {
    /// The binding tap sees the same records on both backends (C8), and nothing for the backend's
    /// own SQL (transactions, schema queries, setup).
    @Test func bindingTapsMatchGRDB() async throws {
        func run(_ backend: BackendKind) async throws -> [BindingRecord] {
            let database = try TestDatabase(.pool, backend: backend) { db in
                try db.execute(sql: "PRAGMA synchronous = NORMAL")
            }
            try await database.writer.write { db in try db.execute(sql: "CREATE TABLE tapped (a, b)") }
            return try await recording {
                try await database.writer.write { db in
                    try db.execute(sql: "INSERT INTO tapped VALUES (?, ?)", arguments: [1, "x"])
                    _ = try db.tableExists("tapped")
                    _ = try Row.fetchAll(db.cachedStatement(sql: "SELECT * FROM tapped WHERE a = ?"), arguments: [1])
                }
                _ = try await database.writer.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM tapped") }
            }
        }
        let grdb = try await run(.grdb)
        let native = try await run(.native)
        #expect(native == grdb)
        #expect(grdb.count == 3)
    }
}
