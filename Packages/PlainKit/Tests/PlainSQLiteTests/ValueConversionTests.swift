import Foundation
import PlainSQLite
import Testing

/// Section 6's conversion table, per path: binding, the fast path (typed fetches, borrowed rows)
/// and the strict path (owned rows). Values sit in an untyped column, so no affinity converts them.
@Suite struct ValueConversionTests {
    let database: TestDatabase

    init() throws {
        database = try TestDatabase(.memory)
        try database.writer.bootstrapWrite { db in try db.execute(sql: "CREATE TABLE p (v)") }
    }

    /// Stores `literal` (SQL) in `p.v`, then runs `body` in a read.
    func withStored<T: Sendable>(_ literal: String, _ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
        try await database.writer.write { db in
            try db.execute(sql: "DELETE FROM p")
            try db.execute(sql: "INSERT INTO p (v) VALUES (\(literal))")
        }
        return try await database.writer.read(body)
    }

    /// Binds `value`, then returns `typeof(v)` and the stored value read back raw.
    func bind(_ value: some DatabaseValueConvertible) async throws -> (String, DatabaseValue) {
        try await database.writer.write { db in
            try db.execute(sql: "DELETE FROM p")
            try db.execute(sql: "INSERT INTO p (v) VALUES (?)", arguments: [value])
            let row = try Row.fetchOne(db, sql: "SELECT typeof(v), v FROM p")!
            return (row[0] as String, row.databaseValue(at: 1))
        }
    }

    // MARK: Binding

    @Test func bindingStorageClasses() async throws {
        #expect(try await bind(42) == ("integer", .integer(42)))
        #expect(try await bind(Int64.max) == ("integer", .integer(.max)))
        #expect(try await bind(1.5) == ("real", .real(1.5)))
        #expect(try await bind(true) == ("integer", .integer(1)))
        #expect(try await bind(false) == ("integer", .integer(0)))
        #expect(try await bind("hé") == ("text", .text("hé")))
        #expect(try await bind(Data([1, 2])) == ("blob", .blob(Data([1, 2]))))
        let id = UUID(uuidString: "5B1E9C1A-7C55-4C3A-9F00-1D2E3F405060")!
        #expect(try await bind(id) == ("blob", .blob(withUnsafeBytes(of: id.uuid) { Data($0) })))
        #expect(try await bind(URL(string: "https://a.example/x?y=1")!) == ("text", .text("https://a.example/x?y=1")))
        #expect(try await bind(Date(timeIntervalSince1970: 0)) == ("text", .text("1970-01-01 00:00:00.000")))
        #expect(try await bind(DatabaseValue.null) == ("null", .null))
        #expect(try await bind(String?.none) == ("null", .null))
    }

    @Test func nanBindsNull() async throws {
        #expect(try await bind(Double.nan) == ("null", .null))
    }

    @Test func emptyDataBindsAZeroLengthBlob() async throws {
        #expect(try await bind(Data()) == ("blob", .blob(Data())))
        let (fast, strict) = try await database.writer.read { db in
            (try Data.fetchOne(db, sql: "SELECT v FROM p"), try Row.fetchOne(db, sql: "SELECT v FROM p")![0] as Data)
        }
        #expect(fast == Data())
        #expect(strict == Data())
    }

    @Test func doublesKeepEveryBit() async throws {
        for value in [1.0000000000000002, .pi, -0.0, .leastNonzeroMagnitude, .greatestFiniteMagnitude] {
            let (type, stored) = try await bind(value)
            #expect(type == "real")
            guard case .real(let back) = stored else { Issue.record("not real"); continue }
            #expect(back.bitPattern == value.bitPattern)
            let fast = try await database.writer.read { db in try Double.fetchOne(db, sql: "SELECT v FROM p") }
            #expect(fast?.bitPattern == value.bitPattern)
        }
    }

    @Test func embeddedNULsSurviveEveryPath() async throws {
        let text = "a\u{0}b"
        #expect(try await bind(text) == ("text", .text(text)))
        let (bytes, fast, strict, cursor) = try await database.writer.read { db in
            let bytes = try Int.fetchOne(db, sql: "SELECT length(CAST(v AS BLOB)) FROM p")
            let fast = try String.fetchOne(db, sql: "SELECT v FROM p")
            let strict: String = try Row.fetchOne(db, sql: "SELECT v FROM p")!["v"]
            let rows = try Row.fetchCursor(db, sql: "SELECT v FROM p")
            let cursor: String = try rows.next()![0]
            return (bytes, fast, strict, cursor)
        }
        #expect(bytes == 3)
        #expect(fast == text)
        #expect(strict == text)
        #expect(cursor == text)

        let blob = Data([0x61, 0, 0x62])
        #expect(try await bind(blob) == ("blob", .blob(blob)))
        #expect(try await database.writer.read { db in try Data.fetchOne(db, sql: "SELECT v FROM p") } == blob)
    }

    // MARK: Integers and reals

    @Test func integersFromReals() async throws {
        // GRDB rounds a REAL toward zero on both paths (StandardLibrary.swift:293-305).
        let (fast, strict, strict64) = try await withStored("2.9") { db in
            let row = try Row.fetchOne(db, sql: "SELECT v FROM p")!
            return (try Int.fetchOne(db, sql: "SELECT v FROM p"), row[0] as Int, row[0] as Int64)
        }
        #expect(fast == 2)
        #expect(strict == 2)
        #expect(strict64 == 2)
    }

    @Test func integerOutOfRangeRealThrowsOnTheStrictPath() async throws {
        await #expect(throws: DatabaseError.self) {
            try await self.withStored("1e30") { db in
                try Row.fetchOne(db, sql: "SELECT v FROM p")!.decode(Int64.self, at: 0)
            }
        }
    }

    @Test func doubleFromInteger() async throws {
        let (fast, strict) = try await withStored("7") { db in
            (try Double.fetchOne(db, sql: "SELECT v FROM p"), try Row.fetchOne(db, sql: "SELECT v FROM p")![0] as Double)
        }
        #expect(fast == 7)
        #expect(strict == 7)
    }

    // MARK: Bool

    @Test func boolFastPathUsesSQLitesConversion() async throws {
        #expect(try await withStored("'1'") { db in try Bool.fetchOne(db, sql: "SELECT v FROM p") } == true)
        #expect(try await withStored("'abc'") { db in try Bool.fetchOne(db, sql: "SELECT v FROM p") } == false)
        #expect(try await withStored("0.5") { db in try Bool.fetchOne(db, sql: "SELECT v FROM p") } == false)
        #expect(try await withStored("2") { db in try Bool.fetchOne(db, sql: "SELECT v FROM p") } == true)
    }

    @Test func boolStrictPathReadsNumbersOnly() async throws {
        #expect(try await withStored("0.5") { db in try Row.fetchOne(db, sql: "SELECT v FROM p")!.decode(Bool.self, at: 0) })
        #expect(try await withStored("0") { db in try Row.fetchOne(db, sql: "SELECT v FROM p")!.decode(Bool.self, at: 0) } == false)
        for literal in ["'1'", "x'01'"] {
            await #expect(throws: DatabaseError.self) {
                try await self.withStored(literal) { db in try Row.fetchOne(db, sql: "SELECT v FROM p")!.decode(Bool.self, at: 0) }
            }
        }
    }

    // MARK: String and Data

    @Test func stringFastPathConvertsAnyType() async throws {
        #expect(try await database.writer.read { db in try String.fetchOne(db, sql: "SELECT 5") } == "5")
        #expect(try await database.writer.read { db in try String.fetchOne(db, sql: "SELECT 1.5") } == "1.5")
        #expect(try await database.writer.read { db in try String.fetchOne(db, sql: "SELECT x'6869'") } == "hi")
    }

    @Test func stringStrictPath() async throws {
        #expect(try await withStored("x'6869'") { db in try Row.fetchOne(db, sql: "SELECT v FROM p")!.decode(String.self, at: 0) } == "hi")
        for literal in ["5", "1.5", "x'ff'"] {
            await #expect(throws: DatabaseError.self) {
                try await self.withStored(literal) { db in try Row.fetchOne(db, sql: "SELECT v FROM p")!.decode(String.self, at: 0) }
            }
        }
    }

    @Test func dataFromText() async throws {
        let (fast, strict) = try await withStored("'hi'") { db in
            (try Data.fetchOne(db, sql: "SELECT v FROM p"), try Row.fetchOne(db, sql: "SELECT v FROM p")![0] as Data)
        }
        #expect(fast == Data("hi".utf8))
        #expect(strict == Data("hi".utf8))
        await #expect(throws: DatabaseError.self) {
            try await self.withStored("5") { db in try Row.fetchOne(db, sql: "SELECT v FROM p")!.decode(Data.self, at: 0) }
        }
    }

    // MARK: UUID and URL

    @Test func uuidReadsTextInAnyCaseAndSixteenByteBlobs() async throws {
        let id = UUID(uuidString: "5B1E9C1A-7C55-4C3A-9F00-1D2E3F405060")!
        for literal in ["'5b1e9c1a-7c55-4c3a-9f00-1d2e3f405060'", "x'5B1E9C1A7C554C3A9F001D2E3F405060'"] {
            let (fast, strict) = try await withStored(literal) { db in
                (try UUID.fetchOne(db, sql: "SELECT v FROM p"), try Row.fetchOne(db, sql: "SELECT v FROM p")![0] as UUID)
            }
            #expect(fast == id)
            #expect(strict == id)
        }
        await #expect(throws: DatabaseError.self) {
            try await self.withStored("'nope'") { db in try UUID.fetchOne(db, sql: "SELECT v FROM p") }
        }
        let set = try await withStored("'5B1E9C1A-7C55-4C3A-9F00-1D2E3F405060'") { db in try UUID.fetchSet(db, sql: "SELECT v FROM p") }
        #expect(set == [id])
    }

    @Test func urlHasNoFastPath() async throws {
        let url = try await withStored("'https://a.example/'") { db in try Row.fetchOne(db, sql: "SELECT v FROM p")!.decode(URL.self, at: 0) }
        #expect(url == URL(string: "https://a.example/"))
        await #expect(throws: DatabaseError.self) {
            try await self.withStored("5") { db in
                let cursor = try Row.fetchCursor(db, sql: "SELECT v FROM p")
                return try cursor.next()!.decode(URL.self, at: 0)
            }
        }
    }

    // MARK: RawRepresentable

    enum Kind: String, DatabaseValueConvertible, StatementColumnDecodable {
        case link, typed
    }

    @Test func rawRepresentableUsesItsRawValue() async throws {
        #expect(try await bind(Kind.typed) == ("text", .text("typed")))
        let (fast, strict) = try await database.writer.read { db in
            (try Kind.fetchOne(db, sql: "SELECT v FROM p"), try Row.fetchOne(db, sql: "SELECT v FROM p")![0] as Kind)
        }
        #expect(fast == .typed)
        #expect(strict == .typed)
        await #expect(throws: DatabaseError.self) {
            try await self.withStored("'other'") { db in try Kind.fetchOne(db, sql: "SELECT v FROM p") }
        }
    }

    // MARK: NULL and failure rules

    @Test func scalarFetchOneIsNilForNoRowAndForNull() async throws {
        let (noRow, null) = try await database.writer.read { db in
            (try Int.fetchOne(db, sql: "SELECT 1 WHERE 0"), try Int.fetchOne(db, sql: "SELECT NULL"))
        }
        #expect(noRow == nil)
        #expect(null == nil)
    }

    @Test func fetchAllAndFetchSetThrowOnNull() async throws {
        await #expect(throws: DatabaseError.self) {
            try await self.database.writer.read { db in try Int.fetchAll(db, sql: "SELECT 1 UNION ALL SELECT NULL") }
        }
        await #expect(throws: DatabaseError.self) {
            try await self.database.writer.read { db in try String.fetchSet(db, sql: "SELECT NULL") }
        }
        let values = try await database.writer.read { db in try Int64.fetchAll(db, sql: "SELECT 1 UNION ALL SELECT 2") }
        #expect(values == [1, 2])
    }

    @Test func optionalDecodeIsNilOnNullAndThrowsOnBadValues() async throws {
        let results = try await database.writer.read { db in
            let row = try Row.fetchOne(db, sql: "SELECT NULL, 'x', 3")!
            return [
                try row.decodeIfPresent(Int.self, at: 0) == nil,
                row[0] as Int? == nil,
                row[0] as DatabaseValue == .null,
                (try? row.decode(Int.self, at: 0)) == nil,
                (try? row.decodeIfPresent(Date.self, at: 1)) == nil,
                row[2] as Int == 3,
            ]
        }
        #expect(results == [true, true, true, true, true, true])
    }
}
