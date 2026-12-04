import Foundation
@testable import PlainSQLite
import SQLite3
import Synchronization
import Testing

// Shared pieces of the fuzz and stress suites (lane Z): a seeded generator, edge values, a
// Plain-like schema, exact rendering of values and errors, and a dump of a database's contents
// that goes through neither backend.
//
// Knobs (environment):
//   PLAIN_FUZZ_SEED       first seed (default 1)
//   PLAIN_FUZZ_SEQUENCES  sequences per run (default 240)
//   PLAIN_FUZZ_SECONDS    keep generating new seeds for this long instead (long runs)
//   PLAIN_FUZZ_TRACE=1    print each seed before it runs (to find the seed of a crash)
//   PLAIN_FUZZ_STRICT=1   also generate and compare what is known to differ (see `FuzzConfig.strict`)
//   PLAIN_STRESS_SCALE    multiplies the stress suites' iteration counts (default 1)

enum FuzzConfig {
    private static func integer(_ name: String) -> Int? {
        ProcessInfo.processInfo.environment[name].flatMap { Int($0) }
    }

    static let firstSeed = UInt64(integer("PLAIN_FUZZ_SEED") ?? 1)
    static let sequences = integer("PLAIN_FUZZ_SEQUENCES") ?? 240
    static let seconds = integer("PLAIN_FUZZ_SECONDS")
    static let trace = ProcessInfo.processInfo.environment["PLAIN_FUZZ_TRACE"] == "1"
    static let stressScale = max(1, integer("PLAIN_STRESS_SCALE") ?? 1)

    /// The default run steers around the differences from GRDB that lane Z already reported, so a
    /// failure always means something new. Strict mode generates and compares them too; each one
    /// is marked `KNOWN` where the generator or the comparison steps around it.
    static let strict = ProcessInfo.processInfo.environment["PLAIN_FUZZ_STRICT"] == "1"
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

// MARK: - Values

/// One argument, as the Swift value a call site would pass.
enum FuzzValue: Sendable, CustomStringConvertible {
    case null
    case int(Int64)
    case real(UInt64) // bit pattern, so NaN payloads and -0.0 print exactly
    case text(String)
    case blob(Data)
    case bool(Bool)
    case date(Double) // seconds since 1970
    case uuid(UUID)
    case url(String)

    var convertible: (any DatabaseValueConvertible)? {
        switch self {
        case .null: nil
        case .int(let value): value
        case .real(let bits): Double(bitPattern: bits)
        case .text(let value): value
        case .blob(let value): value
        case .bool(let value): value
        case .date(let seconds): Date(timeIntervalSince1970: seconds)
        case .uuid(let value): value
        case .url(let value): URL(string: value)!
        }
    }

    var description: String {
        switch self {
        case .null: "nil"
        case .int(let value): "\(value)"
        case .real(let bits): "Double(bitPattern: 0x\(String(bits, radix: 16)))"
        case .text(let value): String(reflecting: value)
        case .blob(let value): "Data(hex: \"\(fuzzHex(value.prefix(40)))\(value.count > 40 ? "…\(value.count) bytes" : "")\")"
        case .bool(let value): "\(value)"
        case .date(let seconds): "Date(timeIntervalSince1970: \(seconds))"
        case .uuid(let value): "UUID(\"\(value.uuidString)\")"
        case .url(let value): "URL(\"\(value)\")"
        }
    }
}

func fuzzHex(_ bytes: some Sequence<UInt8>) -> String {
    bytes.map { String(format: "%02x", $0) }.joined()
}

enum FuzzValues {
    static let integers: [Int64] = [
        0, 1, -1, 2, 7, 42, 255, 256, 65_535, 2_147_483_647, -2_147_483_648, 4_294_967_296,
        9_007_199_254_740_992, 9_007_199_254_740_993, .max, .min, .max - 1, .min + 1,
    ]

    static let reals: [Double] = [
        0, -0.0, 1, -1, 0.5, 1.5, 0.1, -2.25, 1e15, 1e-7, 3.141592653589793, .infinity, -.infinity, .nan,
        -.nan, .greatestFiniteMagnitude, .leastNonzeroMagnitude, .leastNormalMagnitude, 9_007_199_254_740_992,
        9.223372036854775807e18, -9.223372036854775808e18, 1.7976931348623157e308, 4.9e-324, 123_456.789,
    ]

    static let words = ["plain", "browser", "swift", "sqlite", "fast", "native", "tab", "héllo", "wörld", "日本語", "テキスト"]

    static let texts: [String] = [
        "", "a", "plain browser", "swift sqlite fast", "héllo wörld", "日本語 テキスト", "emoji 👩‍👩‍👧‍👦 🏳️‍🌈 👍🏽",
        "nul\u{0}inside", "\u{0}", "trailing\u{0}", "\u{0}leading", "quote ' \" ` ; -- /* */", "123", "-17", "1.5e3",
        " 42 ", "0x10", "2024-01-02 03:04:05.678", "2024-01-02", "2024-01-02T03:04:05Z", "2024-01-02 03:04",
        "\u{FEFF}bom", "\u{FFFD}", "e\u{301}", "line\nbreak\r\n\ttab", "%_like[", "NULL", "true", "inf", "nan",
        "E621E1F8-C36C-495A-93FC-0C247A3E6E5F", "e621e1f8-c36c-495a-93fc-0c247a3e6e5f", "https://example.com/a b?q=ü#f",
        String(repeating: "long text ", count: 500), String(repeating: "é", count: 1_000), "\u{202E}rtl", "🇺🇸🇯🇵",
        "a\u{0}b\u{0}c", "\u{1}\u{2}\u{7f}",
    ]

    static let blobs: [Data] = [
        Data(), Data([0]), Data([0, 0, 0]), Data([0xFF, 0xFE, 0xFD]), Data("text bytes".utf8), Data("2024-01-02 03:04:05".utf8),
        Data([0x61, 0x00, 0x62]), Data(repeating: 0xAB, count: 16), Data(repeating: 0, count: 4_096), Data((0...255).map { UInt8($0) }),
        Data("123".utf8), Data([0xC3]), Data("E621E1F8-C36C-495A-93FC-0C247A3E6E5F".utf8),
    ]

    static let dates: [Double] = [
        0, -1, 1, 0.0005, 0.9996, 1_700_000_000, 1_700_000_000.9996, 1_000_000_000.1234, -62_135_596_800, 253_402_300_800,
        -62_135_769_600, 64_092_211_200, 978_307_200, 1e12, -1e11, 1_709_210_096.789, 951_782_400, 4_102_444_799.999,
        -0.5, 86_399.9995,
    ]

    static let uuids: [UUID] = [
        UUID(uuidString: "E621E1F8-C36C-495A-93FC-0C247A3E6E5F")!, UUID(uuidString: "00000000-0000-0000-0000-000000000000")!,
        UUID(uuidString: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF")!, UUID(uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF")!,
    ]

    static let urls = ["https://example.com/", "https://example.com/a%20b?q=1#frag", "file:///tmp/x", "about:blank", "plain://open?u=%E6%97%A5"]

    static let matches = [
        "plain", "swift OR sqlite", "brow*", "\"plain browser\"", "title:plain", "NEAR(plain browser)", "bad syntax (", "",
        "héllo", "日本語", "a AND", "-x", "address:example", "plain NOT browser", "\"", "p0", "fast native", "*",
    ]

    /// A value of any kind, edge values first.
    static func any(_ rng: inout FuzzRNG) -> FuzzValue {
        switch rng.weighted([8, 18, 14, 22, 12, 4, 8, 4, 2, 4, 4]) {
        case 0: return .null
        case 1: return .int(rng.pick(integers))
        case 2: return .real(rng.pick(reals).bitPattern)
        case 3: return .text(rng.pick(texts))
        case 4: return .blob(rng.pick(blobs))
        case 5: return .bool(rng.chance(50))
        case 6: return .date(rng.pick(dates))
        case 7: return .uuid(rng.pick(uuids))
        case 8: return .url(rng.pick(urls))
        case 9: return .int(Int64(bitPattern: rng.next()))
        default: return .real(rng.next()) // any bit pattern: subnormals, NaN payloads
        }
    }

    static func title(_ rng: inout FuzzRNG) -> FuzzValue {
        if rng.chance(15) { return .null }
        if rng.chance(25) { return .text(rng.pick(texts)) }
        return .text((0..<rng.range(1...4)).map { _ in rng.pick(words) }.joined(separator: " "))
    }
}

// MARK: - Rendering

/// A value with its storage class and every byte or bit: `typeof` and exact contents in one string.
func fuzzRender(_ value: DatabaseValue) -> String {
    switch value {
    case .null: return "NULL"
    case .integer(let value): return "I\(value)"
    case .real(let value): return "R\(String(value.bitPattern, radix: 16))"
    case .text(let value):
        let plain = value.utf8.allSatisfy { $0 >= 0x20 && $0 < 0x7F && $0 != UInt8(ascii: "'") }
        if plain && value.utf8.count <= 60 { return "T'\(value)'" }
        let bytes = Array(value.utf8)
        return bytes.count <= 48 ? "Tx\(fuzzHex(bytes))" : "Tx\(fuzzHex(bytes.prefix(16)))…\(bytes.count)#\(fuzzHash(bytes))"
    case .blob(let value):
        return value.count <= 48 ? "B\(fuzzHex(value))" : "B\(fuzzHex(value.prefix(16)))…\(value.count)#\(fuzzHash(value))"
    }
}

/// FNV-1a, 64 bits: stable across runs and processes (`Hasher` is not).
func fuzzHash(_ bytes: some Sequence<UInt8>) -> String {
    var hash: UInt64 = 0xCBF2_9CE4_8422_2325
    for byte in bytes { hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01B3 }
    return String(hash, radix: 16)
}

func fuzzRender(_ error: any Error) -> String {
    switch error {
    case let error as DatabaseError:
        return "DatabaseError(\(error.extendedResultCode), \(error.message.map { String(reflecting: $0) } ?? "nil"), sql: \(error.sql.map { String(reflecting: String(fuzzTrimmed($0).prefix(120))) } ?? "nil"))"
    case let error as RecordNotFound:
        return "RecordNotFound(\(error.table), \(error.key.map(fuzzRender)))"
    case is CancellationError:
        return "CancellationError"
    case is FuzzAbort:
        return "FuzzAbort"
    default:
        return "\(type(of: error)): \(error)"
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

    static let dropSearch = """
        DROP TRIGGER IF EXISTS historyRanked_ai; DROP TRIGGER IF EXISTS historyRanked_ad;
        DROP TRIGGER IF EXISTS historyRanked_text; DROP TABLE IF EXISTS historyRanked;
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

    /// The tables an observation may track (rowid tables; the update hook skips WITHOUT ROWID).
    static let observable: [(name: String, columns: String)] = [
        ("historyPlace", "id, address, title, frecency, visitCount, lastVisit, searchOrder, payload, anyValue"),
        ("historyVisit", "id, placeID, date, kind"),
        ("tab", "id, position, isArchived, title, sessionData, score, updatedAt, tag"),
        ("favorite", "id, tabID, url, sortKey"),
        ("syncOutbox", "revision, kind, key"),
    ]
}

/// Per-run state the database's connections share: the custom functions' switches and the log of
/// `afterNextTransaction` callbacks.
final class FuzzEnv: Sendable {
    let tracking = Mutex(true)
    /// 0: `fuzz_check` returns its argument. 1: throws a `DatabaseError`. 2: throws another error.
    let failMode = Mutex(0)
    let callbackLog = Mutex<[String]>([])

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
        url = FileManager.default.temporaryDirectory.appending(path: "PlainSQLiteFuzz-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func path(_ name: String) -> String { url.appending(path: name).path }

    deinit { try? FileManager.default.removeItem(at: url) }
}

// MARK: - Raw SQLite (neither backend)

/// A connection over the C API with nothing of PlainSQLite's or GRDB's in between: it builds the
/// starting files and reads the final contents.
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

/// Every table's rows (storage class and exact bytes), the schema, `sqlite_sequence`, and the
/// integrity checks, as lines. `query` runs one statement and returns its rows; `execute` runs a
/// command.
func fuzzDump(
    query: (String) throws -> [[DatabaseValue]], execute: (String) throws -> Void
) -> [String] {
    var lines: [String] = []
    func rows(_ title: String, _ sql: String, fallback: String? = nil) {
        do {
            let result: [[DatabaseValue]]
            do { result = try query(sql) } catch {
                guard let fallback else { throw error }
                result = try query(fallback)
            }
            lines.append("\(title): \(result.count) rows")
            for row in result { lines.append("  " + row.map(fuzzRender).joined(separator: " | ")) }
        } catch {
            lines.append("\(title): ! \(fuzzRender(error))")
        }
    }
    rows("schema", "SELECT type, name, tbl_name, sql FROM sqlite_master ORDER BY type, name")
    let tables = (try? query("SELECT name, sql FROM sqlite_master WHERE type = 'table' ORDER BY name")) ?? []
    for table in tables {
        guard case .text(let name) = table[0] else { continue }
        let isVirtual: Bool = if case .text(let sql) = table[1] { sql.hasPrefix("CREATE VIRTUAL") } else { false }
        if isVirtual {
            do {
                try execute("INSERT INTO \"\(name)\"(\"\(name)\", rank) VALUES ('integrity-check', 1)")
                lines.append("fts \(name): ok")
            } catch {
                lines.append("fts \(name): ! \(fuzzRender(error))")
            }
            continue
        }
        rows("table \(name)", "SELECT rowid, * FROM \"\(name)\" ORDER BY rowid", fallback: "SELECT * FROM \"\(name)\" ORDER BY 1, 2")
    }
    rows("user_version", "PRAGMA user_version")
    rows("integrity_check", "PRAGMA integrity_check")
    rows("foreign_key_check", "PRAGMA foreign_key_check")
    return lines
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

/// An error's SQL without the white space and semicolons around it: for a statement that fails
/// to compile, one backend reports the text as given and the other the trimmed statement, and
/// which does which depends on the access (seeds 5995, 293494). Cosmetic, so not compared.
func fuzzTrimmed(_ sql: String) -> String {
    sql.trimmingCharacters(in: CharacterSet(charactersIn: " \t\n;"))
}
