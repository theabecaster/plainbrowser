import Foundation
@testable import PlainSQLite
import SQLite3
import Synchronization
import Testing

// Shared pieces of the stress and fuzz-finding suites (lane Z): a seeded generator, a Plain-like
// schema with custom functions, temporary folders, a raw SQLite connection, and a deadline.
//
// Knob (environment):
//   PLAIN_STRESS_SCALE    multiplies the stress suites' iteration counts (default 1)

enum FuzzConfig {
    private static func integer(_ name: String) -> Int? {
        ProcessInfo.processInfo.environment[name].flatMap { Int($0) }
    }

    static let stressScale = max(1, integer("PLAIN_STRESS_SCALE") ?? 1)
}

// MARK: - Random numbers

/// SplitMix64: the same sequence for the same seed, on every machine.
struct FuzzRNG: Sendable {
    var state: UInt64

    /// The seed is mixed first: SplitMix64 streams of neighboring raw seeds are the same stream,
    /// one step apart.
    init(seed: UInt64) {
        var z = seed &+ 0x1234_5678_9ABC_DEF1
        z = (z ^ (z >> 33)) &* 0xFF51_AFD7_ED55_8CCD
        z = (z ^ (z >> 33)) &* 0xC4CE_B9FE_1A85_EC53
        state = z ^ (z >> 33)
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// 0..<bound
    mutating func below(_ bound: Int) -> Int { Int(next() % UInt64(max(bound, 1))) }
    mutating func range(_ range: ClosedRange<Int>) -> Int { range.lowerBound + below(range.count) }
    /// True `percent` times out of 100.
    mutating func chance(_ percent: Int) -> Bool { below(100) < percent }
    mutating func pick<T>(_ values: [T]) -> T { values[below(values.count)] }

    /// An index drawn by weight.
    mutating func weighted(_ weights: [Int]) -> Int {
        var roll = below(weights.reduce(0, +))
        for (index, weight) in weights.enumerated() {
            if roll < weight { return index }
            roll -= weight
        }
        return weights.count - 1
    }

    mutating func bytes(_ count: Int) -> Data {
        Data((0..<count).map { _ in UInt8(truncatingIfNeeded: next()) })
    }
}

/// What a fuzzed body throws to roll its transaction back.
struct FuzzAbort: Error {}
/// What the fuzzed SQL function throws when it is not a `DatabaseError`.
struct FuzzFunctionFailure: Error, CustomStringConvertible {
    var description: String { "fuzz function failure" }
}

// MARK: - Schema

/// Plain's shapes in small: camel-case tables, AUTOINCREMENT, foreign keys with cascade and set
/// null, an external-content FTS5 table kept by triggers, a conflict-replace outbox written by
/// triggers that call a custom function, a text-keyed table for upserts, a WITHOUT ROWID table.
enum FuzzSchema {
    static let tables = """
        CREATE TABLE historyPlace (
            id INTEGER PRIMARY KEY AUTOINCREMENT, address TEXT NOT NULL UNIQUE, title TEXT, frecency REAL NOT NULL DEFAULT 0,
            visitCount INTEGER NOT NULL DEFAULT 0, lastVisit DATETIME, searchOrder INTEGER, payload BLOB, anyValue);
        CREATE TABLE historyVisit (
            id INTEGER PRIMARY KEY AUTOINCREMENT, placeID INTEGER NOT NULL REFERENCES historyPlace(id) ON DELETE CASCADE,
            date DATETIME NOT NULL, kind INTEGER);
        CREATE INDEX historyVisit_on_placeID ON historyVisit(placeID);
        CREATE TABLE tab (
            id TEXT PRIMARY KEY NOT NULL, position INTEGER NOT NULL, isArchived BOOLEAN NOT NULL DEFAULT 0, title TEXT,
            sessionData BLOB, score DOUBLE, updatedAt DATETIME, tag);
        CREATE INDEX tab_on_isArchived_position ON tab(isArchived, position);
        CREATE TABLE favorite (
            id INTEGER PRIMARY KEY, tabID TEXT REFERENCES tab(id) ON DELETE SET NULL, url TEXT NOT NULL UNIQUE, sortKey REAL);
        CREATE TABLE syncOutbox (
            revision INTEGER PRIMARY KEY AUTOINCREMENT, kind TEXT NOT NULL, key TEXT NOT NULL, UNIQUE (kind, key) ON CONFLICT REPLACE);
        CREATE TABLE keyValue (key TEXT PRIMARY KEY NOT NULL, value) WITHOUT ROWID;
        """

    static let search = """
        CREATE VIRTUAL TABLE historyRanked USING fts5(
            title, address, content='historyPlace', content_rowid='id', tokenize='unicode61 remove_diacritics 2');
        CREATE TRIGGER historyRanked_ai AFTER INSERT ON historyPlace BEGIN
            INSERT INTO historyRanked(rowid, title, address) VALUES (new.id, new.title, new.address);
        END;
        CREATE TRIGGER historyRanked_ad AFTER DELETE ON historyPlace BEGIN
            INSERT INTO historyRanked(historyRanked, rowid, title, address) VALUES ('delete', old.id, old.title, old.address);
        END;
        CREATE TRIGGER historyRanked_text AFTER UPDATE OF title, address ON historyPlace BEGIN
            INSERT INTO historyRanked(historyRanked, rowid, title, address) VALUES ('delete', old.id, old.title, old.address);
            INSERT INTO historyRanked(rowid, title, address) VALUES (new.id, new.title, new.address);
        END;
        """

    /// Triggers that call the custom functions, as Plain's sync triggers call `plain_sync_tracking()`.
    static let tracking = """
        CREATE TRIGGER tab_sync_ai AFTER INSERT ON tab WHEN fuzz_tracking() BEGIN
            INSERT INTO syncOutbox (kind, key) VALUES ('tab', new.id);
        END;
        CREATE TRIGGER tab_sync_au AFTER UPDATE ON tab WHEN fuzz_tracking() AND (old.position IS NOT new.position OR old.title IS NOT new.title) BEGIN
            INSERT INTO syncOutbox (kind, key) VALUES ('tab', new.id);
        END;
        CREATE TRIGGER tab_sync_ad AFTER DELETE ON tab WHEN fuzz_tracking() BEGIN
            INSERT INTO syncOutbox (kind, key) VALUES ('tabDeleted', old.id);
        END;
        CREATE TRIGGER favorite_sync_ai AFTER INSERT ON favorite WHEN fuzz_tracking() BEGIN
            INSERT INTO syncOutbox (kind, key) VALUES ('favorite', new.url);
        END;
        CREATE TRIGGER tab_guard BEFORE UPDATE OF title ON tab BEGIN
            SELECT fuzz_check(new.title);
        END;
        CREATE TRIGGER keyValue_guard BEFORE INSERT ON keyValue WHEN new.key IN ('rollback', 'abort', 'fail') BEGIN
            SELECT CASE new.key WHEN 'rollback' THEN RAISE(ROLLBACK, 'guard rollback') WHEN 'abort' THEN RAISE(ABORT, 'guard abort')
                ELSE RAISE(FAIL, 'guard fail') END;
        END;
        """

    static let seedRows = """
        INSERT INTO historyPlace (address, title, frecency, visitCount, lastVisit) VALUES
            ('https://example.com/p0', 'plain browser', 10.5, 3, '2024-01-02 03:04:05.678'),
            ('https://example.com/p1', 'swift sqlite', 2, 1, NULL),
            ('https://example.com/p2', NULL, 0, 0, '2023-12-31 23:59:59.999'),
            ('https://example.com/p3', 'héllo wörld 日本語', 7.25, 9, '2024-02-29 12:00:00.000');
        INSERT INTO historyVisit (placeID, date, kind) VALUES (1, '2024-01-02 03:04:05.678', 0), (1, '2024-01-03 00:00:00.000', 1), (4, '2024-02-29 12:00:00.000', NULL);
        INSERT INTO tab (id, position, isArchived, title) VALUES ('t0', 0, 0, 'plain'), ('t1', 1, 0, NULL), ('t2', 2, 1, 'archived tab');
        INSERT INTO favorite (tabID, url, sortKey) VALUES ('t0', 'https://example.com/', 1.5), (NULL, 'about:blank', 2.5);
        INSERT INTO keyValue (key, value) VALUES ('k0', 1), ('k1', 'one');
        """

    static var all: String { [tables, search, seedRows, tracking].joined(separator: "\n") }
}

/// Per-run state the database's connections share: the custom functions' switches.
final class FuzzEnv: Sendable {
    let tracking = Mutex(true)
    /// 0: `fuzz_check` returns its argument. 1: throws a `DatabaseError`. 2: throws another error.
    let failMode = Mutex(0)

    var prepare: @Sendable (Database) throws -> Void {
        { [self] db in
            db.add(function: DatabaseFunction("fuzz_tracking", argumentCount: 0, pure: false) { [self] _ in
                tracking.withLock { $0 }
            })
            db.add(function: DatabaseFunction("fuzz_check", argumentCount: 1, pure: false) { [self] arguments in
                switch failMode.withLock({ $0 }) {
                case 1: throw DatabaseError(resultCode: SQLITE_CONSTRAINT | (7 << 8), message: "fuzz check refused")
                case 2: throw FuzzFunctionFailure()
                default: return arguments[0]
                }
            })
        }
    }
}

// MARK: - Temporary folders

/// A folder under the temporary directory, removed on deinit.
final class FuzzFolder: Sendable {
    let url: URL

    init() throws {
        url = try TestFolders.make("PlainSQLiteFuzz")
    }

    func path(_ name: String) -> String { url.appending(path: name).path }

    deinit { TestFolders.remove(url) }
}

// MARK: - Raw SQLite

/// A connection over the C API with nothing of PlainSQLite's in between: it reads what a closed
/// database left in its file.
final class RawSQLite {
    let handle: OpaquePointer

    init(path: String) throws {
        var handle: OpaquePointer?
        let code = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard code == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw DatabaseError(resultCode: code, message: "raw open failed")
        }
        self.handle = handle
    }

    deinit { sqlite3_close_v2(handle) }

    func execute(_ sql: String) throws {
        var message: UnsafeMutablePointer<CChar>?
        let code = sqlite3_exec(handle, sql, nil, nil, &message)
        defer { sqlite3_free(message) }
        guard code == SQLITE_OK else {
            throw DatabaseError(resultCode: sqlite3_extended_errcode(handle), message: message.map { String(cString: $0) }, sql: sql)
        }
    }

    func query(_ sql: String) throws -> [[DatabaseValue]] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw DatabaseError(resultCode: sqlite3_extended_errcode(handle), message: String(cString: sqlite3_errmsg(handle)), sql: sql)
        }
        defer { sqlite3_finalize(statement) }
        var rows: [[DatabaseValue]] = []
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { return rows }
            guard code == SQLITE_ROW else {
                throw DatabaseError(resultCode: sqlite3_extended_errcode(handle), message: String(cString: sqlite3_errmsg(handle)), sql: sql)
            }
            rows.append((0..<sqlite3_column_count(statement)).map { DatabaseValue(sqliteStatement: statement, index: $0) })
        }
    }
}

// MARK: - Deadlines

/// Runs `body`; if it has not returned after `seconds`, the process stops with `what`. A hang is a
/// deadlock or a continuation that was never resumed, and no test can recover from either.
func fuzzDeadline<T>(_ seconds: Double, _ what: String, _ body: () async throws -> T) async rethrows -> T {
    let watchdog = DispatchWorkItem {
        FileHandle.standardError.write(Data("FUZZ DEADLINE (\(seconds) s): \(what)\n".utf8))
        fatalError("FUZZ DEADLINE (\(seconds) s): \(what)")
    }
    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + seconds, execute: watchdog)
    defer { watchdog.cancel() }
    return try await body()
}
