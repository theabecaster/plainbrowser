import Foundation
import PlainSQLite
import Testing

/// A rowid record whose physical column order differs from its encoding order.
struct Item: RowIDRecord, Equatable, Sendable {
    var id: Int64?
    var name: String
    var score: Double?
    var tag: UUID

    static let table = RecordTable(
        name: "item", columns: ["id", "name", "score", "tag"], primaryKey: ["id"],
        updateColumns: ["tag", "name", "score"] // physical order: id, tag, name, score
    )

    init(id: Int64? = nil, name: String, score: Double? = nil, tag: UUID) {
        self.id = id
        self.name = name
        self.score = score
        self.tag = tag
    }

    init(row: Row) throws {
        id = try row.decodeIfPresent(Int64.self, at: 0)
        name = try row.decode(String.self, at: 1)
        score = try row.decodeIfPresent(Double.self, at: 2)
        tag = try row.decode(UUID.self, at: 3)
    }

    func encode(into values: inout ContiguousArray<DatabaseValue>) {
        values.append(id.databaseValue)
        values.append(name.databaseValue)
        values.append(score.databaseValue)
        values.append(tag.databaseValue)
    }

    mutating func didInsert(rowID: Int64) { id = rowID }

    static let createSQL = "CREATE TABLE item (id INTEGER PRIMARY KEY, tag TEXT NOT NULL, name TEXT NOT NULL, score REAL)"
}

/// A record with a composite, non-rowid key.
struct Pair: StoredRecord, Equatable, Sendable {
    var a: String
    var b: Int
    var value: String

    static let table = RecordTable(name: "pair", columns: ["a", "b", "value"], primaryKey: ["a", "b"], updateColumns: ["value"])

    init(a: String, b: Int, value: String) {
        self.a = a
        self.b = b
        self.value = value
    }

    init(row: Row) throws {
        a = try row.decode(String.self, at: 0)
        b = try row.decode(Int.self, at: 1)
        value = try row.decode(String.self, at: 2)
    }

    func encode(into values: inout ContiguousArray<DatabaseValue>) {
        values.append(a.databaseValue)
        values.append(b.databaseValue)
        values.append(value.databaseValue)
    }
}

@Suite struct RecordTests {
    let database: TestDatabase
    let tag = UUID(uuidString: "00000000-0000-0000-0000-0000000000AA")!

    init() throws {
        database = try TestDatabase(.memory)
        try database.writer.bootstrapWrite { db in
            try db.execute(sql: Item.createSQL)
            try db.execute(sql: "CREATE TABLE pair (a TEXT NOT NULL, b INTEGER NOT NULL, value TEXT, PRIMARY KEY (a, b)) WITHOUT ROWID")
        }
    }

    @Test func generatedSQLHasGRDBsShapes() {
        let item = Item.table
        #expect(item.insertSQL == #"INSERT INTO "item" ("id", "name", "score", "tag") VALUES (?,?,?,?)"#)
        #expect(item.updateSQL == #"UPDATE "item" SET "tag"=?, "name"=?, "score"=? WHERE "id"=?"#)
        #expect(item.upsertSQL == #"INSERT INTO "item" ("id", "name", "score", "tag") VALUES (?,?,?,?) ON CONFLICT DO UPDATE SET "name" = "excluded"."name", "score" = "excluded"."score", "tag" = "excluded"."tag""#)
        #expect(item.deleteByKeySQL == #"DELETE FROM "item" WHERE "id" = ?"#)
        #expect(item.selectByKeySQL == #"SELECT "id", "name", "score", "tag" FROM "item" WHERE "id" = ?"#)
        #expect(item.projection == #""id", "name", "score", "tag""#)
        #expect(item.projection(alias: "i") == #""i"."id", "i"."name", "i"."score", "i"."tag""#)

        let pair = Pair.table
        #expect(pair.updateSQL == #"UPDATE "pair" SET "value"=? WHERE "a"=? AND "b"=?"#)
        #expect(pair.deleteByKeySQL == #"DELETE FROM "pair" WHERE "a" = ? AND "b" = ?"#)
        #expect(pair.upsertSQL == #"INSERT INTO "pair" ("a", "b", "value") VALUES (?,?,?) ON CONFLICT DO UPDATE SET "value" = "excluded"."value""#)
    }

    @Test func helpers() {
        #expect(databaseQuestionMarks(count: 3) == "?,?,?")
        #expect(databaseQuestionMarks(count: 0) == "")
        #expect(#"a"b"#.quotedDatabaseIdentifier == #""a""b""#)
    }

    /// The pattern each Storage record's test follows: `updateColumns` is the physical order.
    @Test func updateColumnsFollowPhysicalOrder() async throws {
        let physical = try await database.writer.read { db in
            try String.fetchAll(db, sql: "SELECT name FROM pragma_table_xinfo('item')")
        }
        #expect(physical.filter { $0 != "id" } == Item.table.updateColumns)
    }

    @Test func insertReportsTheRowIDAndFetchesBack() async throws {
        let (inserted, fetched) = try await database.writer.write { [tag] db in
            var item = Item(name: "a", score: 1.5, tag: tag)
            try item.insert(db)
            return (item, try Item.fetchOne(db, key: item.id!))
        }
        #expect(inserted.id == 1)
        #expect(fetched == inserted)
    }

    @Test func updateAndRecordNotFound() async throws {
        let item = try await database.writer.write { [tag] db in
            var item = Item(name: "a", tag: tag)
            try item.insert(db)
            item.name = "renamed"
            item.score = 9
            try item.update(db)
            return try Item.fetchOne(db, key: item.id!)
        }
        #expect(item?.name == "renamed")
        #expect(item?.score == 9)
        await #expect {
            try await database.writer.write { [tag] db in try Item(id: 42, name: "x", tag: tag).update(db) }
        } throws: { error in
            (error as? RecordNotFound)?.table == "item" && (error as? RecordNotFound)?.key == [.integer(42)]
        }
    }

    @Test func saveInsertsOrUpdates() async throws {
        let items = try await database.writer.write { [tag] db in
            var fresh = Item(name: "fresh", tag: tag)
            try fresh.save(db) // nil key: insert
            fresh.name = "updated"
            try fresh.save(db) // existing key: update
            var explicit = Item(id: 10, name: "explicit", tag: tag)
            try explicit.save(db) // absent key: update fails, insert
            return try Item.fetchAll(db, sql: "SELECT \(Item.table.projection) FROM item ORDER BY id")
        }
        #expect(items.map(\.name) == ["updated", "explicit"])
        #expect(items.map(\.id) == [1, 10])
    }

    @Test func upsertAndDelete() async throws {
        let (pairs, deleted, deletedAgain) = try await database.writer.write { db in
            try Pair(a: "x", b: 1, value: "one").upsert(db)
            try Pair(a: "x", b: 1, value: "uno").upsert(db)
            try Pair(a: "x", b: 2, value: "two").insert(db)
            try Pair(a: "x", b: 2, value: "dos").save(db)
            try Item(id: 5, name: "gone", tag: UUID()).insert(db)
            let deleted = try Item.deleteOne(db, key: 5)
            let deletedAgain = try Item.deleteOne(db, key: 5)
            return (try Pair.fetchAll(db, sql: "SELECT a, b, value FROM pair ORDER BY b"), deleted, deletedAgain)
        }
        #expect(pairs.map(\.value) == ["uno", "dos"])
        #expect(deleted)
        #expect(deletedAgain == false)
    }

    @Test func fetchFromCallerSQLWithAnAlias() async throws {
        let names = try await database.writer.write { [tag] db in
            for name in ["a", "b"] {
                var item = Item(name: name, tag: tag)
                try item.insert(db)
            }
            let statement = try db.cachedStatement(sql: "SELECT \(Item.table.projection(alias: "i")) FROM item i WHERE i.name = ?")
            let one = try Item.fetchOne(db, sql: "SELECT \(Item.table.projection) FROM item WHERE name = ?", arguments: ["b"])
            return [one?.name] + (try Item.fetchAll(statement, arguments: ["a"])).map(\.name)
        }
        #expect(names == ["b", "a"])
    }

    @Test func decodeFailuresThrow() async throws {
        await #expect(throws: DatabaseError.self) {
            try await self.database.writer.write { db in
                try db.execute(sql: "INSERT INTO item (id, tag, name) VALUES (1, 'not a uuid', 'x')")
                return try Item.fetchOne(db, key: 1)
            }
        }
    }
}
