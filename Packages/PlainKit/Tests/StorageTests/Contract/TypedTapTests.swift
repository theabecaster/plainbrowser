import Foundation
import PlainSQLite
import SQLite3
import Testing

/// How the harness joins tapped bindings to traced statements (`TypedTap`).
@Suite struct TypedTapTests {
    /// A tapped execution gets its bindings; running the same `sqlite3_stmt` again without the
    /// tap (reset and step through the C API) gets none, so the missing-tap check would fire.
    @Test func anUntappedRepeatOfATappedStatementHasNoBindings() async throws {
        let database = try InMemoryDatabase()
        try await database.write { db in try db.execute(sql: "CREATE TABLE t (a)") }
        let recorder = try SQLRecorder(writer: database)
        defer { try? recorder.detach() }
        try await database.writeWithoutTransaction { db in
            let statement = try db.cachedStatement(sql: "INSERT INTO t (a) VALUES (?)")
            try statement.execute(arguments: [1])
            let handle = statement.sqliteStatement
            sqlite3_reset(handle)
            #expect(sqlite3_step(handle) == SQLITE_DONE)
            sqlite3_reset(handle)
            // Tapped again: the bindings come back.
            try statement.execute(arguments: [2])
        }
        let inserts = recorder.take().filter { $0.sql.hasPrefix("INSERT") }
        #expect(inserts.count == 3)
        #expect(inserts.map(\.typed) == [[.integer(1)], nil, [.integer(2)]])
    }

    /// A connection no recorder traces leaves nothing behind for one that is traced.
    @Test func tapsOnAnUntracedConnectionAreNotKept() async throws {
        let untraced = try InMemoryDatabase()
        let traced = try InMemoryDatabase()
        for database in [untraced, traced] { try await database.write { db in try db.execute(sql: "CREATE TABLE t (a)") } }
        try await untraced.write { db in try db.execute(sql: "INSERT INTO t (a) VALUES (?)", arguments: [9]) }
        let recorder = try SQLRecorder(writer: traced)
        defer { try? recorder.detach() }
        try await traced.write { db in try db.execute(sql: "INSERT INTO t (a) VALUES (?)", arguments: [3]) }
        #expect(recorder.take().filter { $0.sql.hasPrefix("INSERT") }.map(\.typed) == [[.integer(3)]])
    }

    /// The harness owns the process-wide hook: no other StorageTests file sets or clears it.
    @Test func onlyTheHarnessTouchesTheHook() throws {
        let folder = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        var found: [String] = []
        let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)
        while let url = walker?.nextObject() as? URL {
            guard url.pathExtension == "swift", url.lastPathComponent != "TypedBindings.swift",
                  url.lastPathComponent != "TypedTapTests.swift" else { continue }
            if try String(contentsOf: url, encoding: .utf8).contains("_bindingTap") { found.append(url.lastPathComponent) }
        }
        #expect(found.isEmpty, "\(found)")
    }
}
