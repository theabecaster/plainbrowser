import Foundation
import GRDB
import PlainSQLite
@testable import Storage
import Testing

/// Two fresh databases: GRDB's frozen record writes to `oracle`, the app's `StoredRecord` to
/// `stored`. Every step must leave both with the same cells and return the same records.
private struct OraclePair<O: MutablePersistableRecord & FetchableRecord & Codable, S: StoredRecord & Codable & SendableMetatype> {
    let oracle: OracleDatabase
    let stored: OracleDatabase
    let table: String

    init() async throws {
        oracle = try await OracleDatabase()
        stored = try await OracleDatabase()
        table = S.table.name
        #expect(table == O.databaseTableName)
    }

    /// Runs one operation on each sample, on both sides, and compares what it returned and stored.
    func write(
        _ samples: [O],
        oracle oracleOperation: @escaping @Sendable (inout O, GRDB.Database) throws -> Void,
        stored storedOperation: @escaping @Sendable (inout S, PlainSQLite.Database) throws -> Void,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let data = try EncodingOracle.samples(samples)
        let fromOracle = try await EncodingOracle.writeOracle(O.self, data, into: oracle, oracleOperation)
        let fromStored = try await EncodingOracle.writeStored(S.self, data, into: stored, storedOperation)
        #expect(fromStored == fromOracle, "records returned", sourceLocation: sourceLocation)
        try await expectSameCells(sourceLocation: sourceLocation)
    }

    /// Raw SQL on both sides: rows in storage classes no record writes.
    func execute(_ sql: String) async throws {
        for database in [oracle, stored] {
            try await database.queue.write { db in try db.execute(sql: sql) }
        }
    }

    func expectSameCells(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let oracleCells = try await EncodingOracle.dump(oracle, table: table)
        let storedCells = try await EncodingOracle.dump(stored, table: table)
        #expect(!oracleCells.isEmpty, sourceLocation: sourceLocation)
        #expect(storedCells == oracleCells, "cells of \(table)", sourceLocation: sourceLocation)
    }

    /// Every row decodes to the same record (or fails on both), read by GRDB's record and by the
    /// `StoredRecord`, from the database GRDB wrote.
    func expectSameReads(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let byOracle = try await EncodingOracle.readOracle(O.self, table: table, from: oracle)
        let byStored = try await EncodingOracle.readStored(S.self, from: oracle)
        #expect(!byOracle.isEmpty, sourceLocation: sourceLocation)
        #expect(byStored == byOracle, "reads of \(table)", sourceLocation: sourceLocation)
    }
}

/// Values at the edges of each column type: dates that round to the millisecond (one up into the
/// next second), before 1970 and far ahead; text with quotes, accents and emoji; empty values.
private enum Samples {
    static let dates: [Date] = [
        Date(timeIntervalSince1970: 1_800_000_000.123_456),
        Date(timeIntervalSince1970: 4_102_444_799.999_6),
        Date(timeIntervalSince1970: -86_400.5),
        Date(timeIntervalSinceReferenceDate: 0),
    ]
    static let urls: [URL] = [
        URL(string: "https://example.com/a?b=c#d")!,
        URL(string: "https://example.com/caf%C3%A9?q=%20x")!,
        URL(string: "file:///tmp/a%20b.txt")!,
        URL(string: "about:blank")!,
    ]
    static let texts = ["", "Café: 日本語 🚀", "it's \"quoted\"", String(repeating: "long ", count: 200)]
    static let uuids = [UUID(), UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!, UUID(), UUID()]

    static func date(_ index: Int) -> Date { dates[index % dates.count] }
    static func url(_ index: Int) -> URL { urls[index % urls.count] }
    static func text(_ index: Int) -> String { texts[index % texts.count] }
    static func uuid(_ index: Int) -> UUID { uuids[index % uuids.count] }
}

/// The encoding oracle: each record's hand-written `StoredRecord` conformance writes the same
/// cells, returns the same ids and reads back the same values as GRDB's Codable record did
/// (docs/research/own-sqlite-design.md, section 6, "The 10 records").
@Suite struct EncodingOracleTests {
    @Test func historyVisit() async throws {
        let pair = try await OraclePair<OracleHistoryVisit, HistoryVisit>()
        let samples = (0..<4).map {
            OracleHistoryVisit(
                id: nil, url: Samples.url($0), title: $0 == 1 ? nil : Samples.text($0), visitedAt: Samples.date($0),
                kind: $0.isMultiple(of: 2) ? .link : .typed
            )
        }
        try await pair.write(samples, oracle: { try $0.insert($1) }, stored: { try $0.insert($1) })
        // Rows GRDB never wrote: a date as seconds, a kind out of range, a kind as text, no URL.
        try await pair.execute("""
            INSERT INTO historyVisit (url, title, visitedAt, kind) VALUES
            ('https://a.example', 'x', 1700000000, 1), ('https://b.example', NULL, '2024-01-02 03:04:05.678', 7),
            ('https://c.example', NULL, '2024-01-02', '1'), ('', NULL, '2024-01-02 03:04', 0)
            """)
        try await pair.expectSameReads()
    }

    @Test func historyPlace() async throws {
        let pair = try await OraclePair<OracleHistoryPlace, HistoryPlace>()
        let frecencies = [0, 1.5, 1e-300, 123_456.789_012_345_6]
        var samples = (0..<4).map {
            OracleHistoryPlace(
                id: nil, url: Samples.url($0), address: Samples.text($0 + 1), title: $0 == 2 ? nil : Samples.text($0),
                visitCount: $0 * 1_000_003, lastVisitedAt: Samples.date($0), frecency: frecencies[$0]
            )
        }
        try await pair.write(samples, oracle: { try $0.insert($1) }, stored: { try $0.insert($1) })
        // Updates by id: every non-key column, in physical order; a missing id throws on both.
        for index in samples.indices {
            samples[index].id = Int64(index + 1)
            samples[index].visitCount += 1
            samples[index].title = index == 0 ? nil : "t\(index)"
            samples[index].frecency *= -2
        }
        samples.append(OracleHistoryPlace(
            id: 99, url: Samples.url(0), address: "", title: nil, visitCount: 0, lastVisitedAt: Samples.date(0), frecency: 0
        ))
        try await pair.write(samples, oracle: { try $0.update($1) }, stored: { try $0.update($1) })
        try await pair.execute("""
            INSERT INTO historyPlace (url, address, title, visitCount, lastVisitedAt, frecency) VALUES
            ('https://z.example', 'z.example', NULL, '12', '2030-01-01 00:00:00.000', '2.5'),
            ('https://y.example', 'y.example', NULL, 1, 'not a date', 0)
            """)
        try await pair.expectSameReads()
    }

    @Test func favorite() async throws {
        let pair = try await OraclePair<OracleFavorite, Favorite>()
        let samples = (0..<4).map {
            OracleFavorite(id: nil, url: Samples.url($0), title: $0 == 3 ? nil : Samples.text($0), position: $0 - 1)
        }
        try await pair.write(samples, oracle: { try $0.insert($1) }, stored: { try $0.insert($1) })
        try await pair.expectSameReads()
    }

    @Test func readingListItem() async throws {
        let pair = try await OraclePair<OracleReadingListItem, ReadingListItem>()
        var samples = (0..<4).map {
            OracleReadingListItem(
                id: nil, url: Samples.url($0), address: Samples.text($0 + 2), title: Samples.text($0),
                siteName: $0 == 1 ? nil : "Site", excerpt: $0 == 2 ? nil : Samples.text($0 + 1), addedAt: Samples.date($0),
                readAt: $0.isMultiple(of: 2) ? nil : Samples.date($0 + 1), copyLength: $0 == 0 ? nil : $0 * 7_000
            )
        }
        // `save` with no id inserts.
        try await pair.write(samples, oracle: { try $0.save($1) }, stored: { try $0.save($1) })
        for index in samples.indices {
            samples[index].id = Int64(index + 1)
            samples[index].readAt = index == 1 ? nil : Samples.date(index + 2)
        }
        try await pair.write(samples, oracle: { try $0.update($1) }, stored: { try $0.update($1) })
        // `save` with an id: updates it when stored, inserts it when not.
        samples[0].title = "saved again"
        var unstored = samples[1]
        unstored.id = 50
        unstored.url = URL(string: "https://unstored.example")!
        try await pair.write([samples[0], unstored], oracle: { try $0.save($1) }, stored: { try $0.save($1) })
        try await pair.execute("""
            INSERT INTO readingListItem (url, address, addedAt, copyLength) VALUES
            ('https://r.example', 'r.example', 1800000000.25, 3.9), ('https://s.example', 's.example', x'00', NULL)
            """)
        try await pair.expectSameReads()
    }

    @Test func closedTabRecord() async throws {
        let pair = try await OraclePair<OracleClosedTabRecord, ClosedTabRecord>()
        let samples = (0..<4).map {
            OracleClosedTabRecord(
                rowID: nil, batchID: Samples.uuid($0), tabPosition: $0, closedAt: Samples.date($0), id: Samples.uuid($0 + 1),
                windowID: Samples.uuid($0 + 2), windowIndex: $0 * 3, previousTabID: $0 == 0 ? nil : Samples.uuid($0 + 3),
                pane: $0 == 1 ? nil : $0, wasFocused: $0 == 2, splitID: $0 == 3 ? Samples.uuid($0) : nil,
                splitSide: $0 == 3 ? 1 : nil, splitFocused: $0 == 3, url: $0 == 2 ? nil : Samples.url($0),
                title: Samples.text($0), openerID: $0 == 1 ? Samples.uuid(0) : nil, isPinned: $0 == 0,
                createdAt: Samples.date($0 + 1), lastActiveAt: Samples.date($0 + 2), thumbnailFile: $0 == 0 ? nil : "t\($0).jpg",
                thumbnailRevision: $0 == 0 ? nil : $0, profileID: Samples.uuid($0 + 3)
            )
        }
        try await pair.write(samples, oracle: { try $0.insert($1) }, stored: { try $0.insert($1) })
        try await pair.execute("""
            INSERT INTO closedTab (batchID, tabPosition, closedAt, id, windowID, windowIndex, wasFocused, isPinned,
                createdAt, lastActiveAt, profileID) VALUES
            ('0e5a1e2c-3b2f-4b8e-9d7a-8c6b5a4f3e2d', 0, 0, x'0123456789abcdef0123456789abcdef',
                '0E5A1E2C-3B2F-4B8E-9D7A-8C6B5A4F3E2D', 0, 'yes', 2, 1.5, '2024-01-02 03:04:05+01:00',
                '0E5A1E2C-3B2F-4B8E-9D7A-8C6B5A4F3E2D'),
            ('not a uuid', 0, 0, '0E5A1E2C-3B2F-4B8E-9D7A-8C6B5A4F3E2D', '0E5A1E2C-3B2F-4B8E-9D7A-8C6B5A4F3E2D', 0, 0, 0,
                0, 0, '0E5A1E2C-3B2F-4B8E-9D7A-8C6B5A4F3E2D')
            """)
        try await pair.expectSameReads()
    }

    @Test func tabRecord() async throws {
        let pair = try await OraclePair<OracleTabRecord, TabRecord>()
        var samples = (0..<4).map {
            OracleTabRecord(
                id: Samples.uuid($0), url: $0 == 3 ? nil : Samples.url($0), title: $0 == 2 ? nil : Samples.text($0),
                position: $0, lastActiveAt: Samples.date($0), isArchived: $0 == 1, archivedAt: $0 == 1 ? Samples.date(2) : nil,
                windowID: $0 == 1 ? nil : Samples.uuid(0), openerID: $0 == 2 ? Samples.uuid(1) : nil, isPinned: $0 == 0,
                createdAt: $0 == 3 ? nil : Samples.date($0 + 1), thumbnailFile: $0 == 0 ? "a.jpg" : nil,
                thumbnailRevision: $0 == 0 ? 4 : nil, profileID: Samples.uuid($0 + 1)
            )
        }
        try await pair.write(samples, oracle: { try $0.upsert($1) }, stored: { try $0.upsert($1) })
        // Upsert over stored rows: every non-key column follows; and one new row.
        for index in samples.indices {
            samples[index].title = "upserted \(index)"
            samples[index].isArchived.toggle()
            samples[index].position += 10
        }
        samples.append(OracleTabRecord(
            id: UUID(), url: nil, title: nil, position: -1, lastActiveAt: Samples.date(1), isArchived: false, archivedAt: nil,
            windowID: nil, openerID: nil, isPinned: false, createdAt: nil, thumbnailFile: nil, thumbnailRevision: nil,
            profileID: Samples.uuid(0)
        ))
        try await pair.write(samples, oracle: { try $0.upsert($1) }, stored: { try $0.upsert($1) })
        try await pair.execute("""
            INSERT INTO tab (id, url, title, position, lastActiveAt, isArchived, profileID) VALUES
            ('0e5a1e2c-3b2f-4b8e-9d7a-8c6b5a4f3e2d', 'https://t.example', NULL, '7', 1700000000, 2,
                x'0123456789abcdef0123456789abcdef'),
            ('1E5A1E2C-3B2F-4B8E-9D7A-8C6B5A4F3E2D', NULL, NULL, 0, 'garbage', 0, '1E5A1E2C-3B2F-4B8E-9D7A-8C6B5A4F3E2D'),
            ('zzz', NULL, NULL, 0, 0, 0, '1E5A1E2C-3B2F-4B8E-9D7A-8C6B5A4F3E2D')
            """)
        try await pair.expectSameReads()
    }

    @Test func profileRecord() async throws {
        let pair = try await OraclePair<OracleProfileRecord, ProfileRecord>()
        let samples = (0..<4).map { OracleProfileRecord(id: Samples.uuid($0), name: Samples.text($0), position: $0) }
        try await pair.write(samples, oracle: { try $0.insert($1) }, stored: { try $0.insert($1) })
        try await pair.expectSameReads()
    }

    @Test func tabWindowRecord() async throws {
        let pair = try await OraclePair<OracleTabWindowRecord, TabWindowRecord>()
        let samples = (0..<4).map {
            OracleTabWindowRecord(
                id: Samples.uuid($0), position: $0, panes: $0 == 0 ? "" : "\(Samples.uuid(1).uuidString),", focusedPane: $0 % 2,
                profileID: Samples.uuid($0 + 1), splits: $0 == 2 ? "[{\"id\":\"x\"}]" : ""
            )
        }
        try await pair.write(samples, oracle: { try $0.insert($1) }, stored: { try $0.insert($1) })
        try await pair.expectSameReads()
    }

    @Test func favicon() async throws {
        let pair = try await OraclePair<OracleFavicon, Favicon>()
        var samples = (0..<4).map {
            OracleFavicon(
                // Stored as given: the app's initializer lowercases, decoding never does.
                host: $0 == 1 ? "Mixed.Example.COM" : "h\($0).example",
                data: $0 == 0 ? Data() : Data((0..<($0 * 50)).map { UInt8($0 % 256) }), updatedAt: Samples.date($0)
            )
        }
        try await pair.write(samples, oracle: { try $0.upsert($1) }, stored: { try $0.upsert($1) })
        samples[0].data = Data([0, 0, 0])
        samples[1].updatedAt = Samples.date(3)
        try await pair.write(samples, oracle: { try $0.upsert($1) }, stored: { try $0.upsert($1) })
        try await pair.execute("""
            INSERT INTO favicon (host, data, updatedAt) VALUES ('text.example', 'abc', '2024-01-02'),
            ('int.example', 42, 1800000000)
            """)
        try await pair.expectSameReads()
    }

    @Test func downloadEntry() async throws {
        let pair = try await OraclePair<OracleDownloadEntry, DownloadEntry>()
        var samples = (0..<4).map {
            OracleDownloadEntry(
                id: Samples.uuid($0), fileName: Samples.text($0 + 1), sourceURL: $0 == 1 ? nil : Samples.url($0),
                bytes: [0, 1, Int64.max, -5][$0], finishedAt: Samples.date($0)
            )
        }
        // `save` with a UUID key: an update first, then an insert when nothing was updated.
        try await pair.write(samples, oracle: { try $0.save($1) }, stored: { try $0.save($1) })
        samples[2].fileName = "renamed.zip"
        try await pair.write(samples, oracle: { try $0.save($1) }, stored: { try $0.save($1) })
        try await pair.expectSameReads()
    }
}
