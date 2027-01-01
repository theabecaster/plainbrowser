import BrowserCore
import Foundation
import PerfSignposts
import PlainSQLite
import Synchronization

/// The address bar's full-text index over history, ordered by frecency (docs/decisions.md,
/// "Frecency-ordered history index").
///
/// FTS5 returns matches in rowid order and can stop at a `LIMIT`. This index (`historyRanked`) uses
/// `historyPlace.searchOrder`, an integer that grows as frecency falls, as its rowid, so a walk
/// gives the best matches first and a keystroke reads about as many rows as it shows. The first
/// index (`historySearch`) used the page's id and had to read every match; it stays only until its
/// pages are moved.
///
/// `searchOrder` is the stored frecency key (`Frecency`), quantized to 2^-26 (about 0.06 s of visit
/// time) and shifted left 24 bits; the low bits tell apart pages in the same quantum, in the order
/// they reached it. Triggers keep it and the index in step with every write.
enum HistorySearchIndex {
    /// Frecency keys are clamped to ±2^12 (they are about 230 and grow by about 8.4 a year), so
    /// `quantum * 2^24` stays inside 62 bits.
    static let keyLimit = 4_096.0
    static let quantumScale = 67_108_864.0
    /// 2^24 pages fit in one quantum.
    static let slots: Int64 = 16_777_216

    static func base(_ frecency: String) -> String {
        "(-(CAST(max(-\(keyLimit), min(\(keyLimit), \(frecency))) * \(quantumScale) AS INTEGER) * \(slots)))"
    }

    /// A free `searchOrder` for a page with `frecency` (an SQL expression): after the pages already
    /// in its quantum. One range seek on the unique index. A full quantum sends the page after
    /// every page, which is always free, rather than into the next quantum's first place.
    static func order(_ frecency: String) -> String {
        let base = base(frecency)
        return """
            (SELECT CASE
                WHEN max(searchOrder) IS NULL THEN \(base)
                WHEN max(searchOrder) < \(base) + \(slots - 1) THEN max(searchOrder) + 1
                ELSE (SELECT max(searchOrder) + 1 FROM \(Schema.historyPlace))
             END FROM \(Schema.historyPlace)
             WHERE searchOrder BETWEEN \(base) AND \(base) + \(slots - 1))
            """
    }

    static func quantumEnd(_ order: Int64) -> Int64 {
        let start = order >= 0 ? order / slots * slots : -((-order + slots - 1) / slots) * slots
        return start + slots - 1
    }

    /// ASCII punctuation an address's lead skips at its start.
    static let leadTrimmed = "!\"#$%&'()*+,-./:;<=>?@[\\]^_`{|}~"
    /// What ends an address's lead: the same ASCII punctuation, so a lead is one word.
    static let leadEnds = Set(leadTrimmed.unicodeScalars)

    /// An address's lead (an SQL expression over `address`): its first word, the text before the
    /// first ASCII punctuation once leading punctuation is skipped ("github" for
    /// "github.com/apple"), or the whole address when that word has no ASCII letter or digit (so
    /// its first token is never lost). Leads have an index of their own (`historyLead`), so walks
    /// for addresses that start with the text never read the postings of words in titles and paths:
    /// FTS5 keeps one doclist per term for all of a table's columns.
    static func lead(_ address: String) -> String {
        let quoted = { (text: String) in "'" + text.replacingOccurrences(of: "'", with: "''") + "'" }
        let ends = leadEnds.sorted().map {
            "CASE instr(t, \(quoted(String($0)))) WHEN 0 THEN length(t) + 1 ELSE instr(t, \(quoted(String($0)))) END"
        }
        return """
            (SELECT CASE WHEN word GLOB '*[A-Za-z0-9]*' THEN word ELSE a END FROM (
                SELECT a, substr(t, 1, min(\(ends.joined(separator: ", "))) - 1) AS word FROM (
                    SELECT \(address) AS a, ltrim(\(address), \(quoted(leadTrimmed))) AS t)))
            """
    }

    /// `lead` for typed text, scalar by scalar as SQLite reads it, and whether it is the whole text
    /// (nothing past the first label). A label without an ASCII letter or digit stands for the
    /// whole text.
    static func lead(ofText text: String) -> (lead: String, isWhole: Bool) {
        let scalars = text.unicodeScalars.drop { leadEnds.contains($0) }
        let label = scalars.prefix { !leadEnds.contains($0) }
        let hasToken = label.contains { $0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0)) }
        guard hasToken else { return (text, true) }
        return (String(String.UnicodeScalarView(label)), label.count == scalars.count)
    }

    /// Creates `searchOrder`, the indexes and the triggers that keep them current (migration
    /// `v12.historyRanked`). `assignOrder` moves in the pages already in history.
    static func create(in db: Database) throws {
        let place = Schema.historyPlace, ranked = Schema.historyRanked, leads = Schema.historyLead
        let content = Schema.historyRankedContent
        try db.execute(sql: #"ALTER TABLE "\#(place)" ADD COLUMN "searchOrder" INTEGER"#)
        try db.execute(sql: "CREATE UNIQUE INDEX historyPlace_on_searchOrder ON \(place)(searchOrder)")
        // Addresses folded as `LIKE` folds them, for the rare text whose lead walk reads many leads
        // and keeps few (`AppDatabase.addressRows`).
        try db.execute(sql: "CREATE INDEX historyPlace_on_address ON \(place)(address COLLATE NOCASE)")
        try db.execute(sql: """
            CREATE VIEW \(content) AS
            SELECT searchOrder, title, address, \(lead("address")) AS lead FROM \(place)
            """)
        // Diacritics removed, title and address. Prefix indexes for one to four letters make the
        // prefix of a word being typed one lazy, ordered read; longer words read their own terms'
        // doclists.
        try db.execute(sql: """
            CREATE VIRTUAL TABLE \(ranked) USING fts5(
                title, address, content='\(content)', content_rowid='searchOrder',
                tokenize='unicode61 remove_diacritics 2', prefix='1 2 3 4')
            """)
        // One or two short tokens a page, so prefix indexes up to eight letters cost little and
        // keep a typed host lazy and ordered.
        try db.execute(sql: """
            CREATE VIRTUAL TABLE \(leads) USING fts5(
                lead, content='\(content)', content_rowid='searchOrder',
                tokenize='unicode61 remove_diacritics 2', prefix='1 2 3 4 5 6 7 8')
            """)
        func add(_ id: String) -> String {
            """
            INSERT INTO \(ranked)(rowid, title, address) SELECT searchOrder, title, address FROM \(place) WHERE id = \(id);
            INSERT INTO \(leads)(rowid, lead) SELECT searchOrder, \(lead("address")) FROM \(place) WHERE id = \(id);
            """
        }
        let remove = """
            INSERT INTO \(ranked)(\(ranked), rowid, title, address)
                SELECT 'delete', old.searchOrder, old.title, old.address WHERE old.searchOrder IS NOT NULL;
            INSERT INTO \(leads)(\(leads), rowid, lead)
                SELECT 'delete', old.searchOrder, \(lead("old.address")) WHERE old.searchOrder IS NOT NULL;
            """
        // Exactly one of the two update triggers runs for any update of the title, the address
        // or the frecency, so the entries are removed with the values they were made from.
        try db.execute(sql: """
            CREATE TRIGGER historyRanked_ai AFTER INSERT ON \(place) BEGIN
                UPDATE \(place) SET searchOrder = \(order("new.frecency")) WHERE id = new.id;
                \(add("new.id"))
            END;
            CREATE TRIGGER historyRanked_ad AFTER DELETE ON \(place) WHEN old.searchOrder IS NOT NULL BEGIN
                \(remove)
            END;
            CREATE TRIGGER historyRanked_frecency AFTER UPDATE OF frecency ON \(place)
            WHEN new.frecency IS NOT old.frecency BEGIN
                \(remove)
                UPDATE \(place) SET searchOrder = \(order("new.frecency")) WHERE id = new.id;
                \(add("new.id"))
            END;
            CREATE TRIGGER historyRanked_text AFTER UPDATE OF title, address ON \(place)
            WHEN new.frecency IS old.frecency AND old.searchOrder IS NOT NULL BEGIN
                \(remove)
                \(add("new.id"))
            END;
            """)
        // The first index's synchronization trigger (`__historySearch_au`) covers all columns, so
        // every visit would rewrite its entry. Until that index goes, it follows only the columns
        // it indexes; its rowid, the page's id, never changes.
        let legacy = Schema.historySearch
        try db.execute(sql: """
            DROP TRIGGER IF EXISTS "__\(legacy)_au";
            CREATE TRIGGER \(legacy)_text AFTER UPDATE OF title, address ON \(place) BEGIN
                INSERT INTO \(legacy)(\(legacy), rowid, title, address) VALUES ('delete', old.id, old.title, old.address);
                INSERT INTO \(legacy)(rowid, title, address) VALUES (new.id, new.title, new.address);
            END;
            """)
    }

    /// Gives up to `limit` pages without a `searchOrder` theirs, and indexes them. Returns how many
    /// it moved. Each call is one step: the next one carries on with the pages still left.
    static func assignOrder(limit: Int, in db: Database) throws -> Int {
        let place = Schema.historyPlace, ranked = Schema.historyRanked, leads = Schema.historyLead
        let pages = try Row.fetchAll(
            db, sql: "SELECT id, frecency FROM \(place) WHERE searchOrder IS NULL LIMIT ?", arguments: [limit])
        guard !pages.isEmpty else { return 0 }
        // No trigger of the new indexes watches `searchOrder` alone, so the entries are added here.
        // The frecency is an argument: inside `order`'s subquery a bare column would name the
        // subquery's own rows.
        let assign = try db.makeStatement(sql: "UPDATE \(place) SET searchOrder = \(order(":frecency")) WHERE id = :id")
        let index = try db.makeStatement(sql: """
            INSERT INTO \(ranked)(rowid, title, address) SELECT searchOrder, title, address FROM \(place) WHERE id = ?
            """)
        let indexLead = try db.makeStatement(sql: """
            INSERT INTO \(leads)(rowid, lead) SELECT searchOrder, \(lead("address")) FROM \(place) WHERE id = ?
            """)
        for page in pages {
            let id: Int64 = page["id"]
            let frecency: Double = page["frecency"]
            try assign.execute(arguments: ["frecency": frecency, "id": id])
            try index.execute(arguments: [id])
            try indexLead.execute(arguments: [id])
        }
        return pages.count
    }


    static func isMoving(in db: Database) throws -> Bool {
        try db.tableExists(Schema.historySearch)
    }

    /// Once every page has a `searchOrder`: drops the first index and its triggers, and returns
    /// true. Returns false while pages are left.
    static func finishIfDone(in db: Database) throws -> Bool {
        guard try db.tableExists(Schema.historySearch) else { return true }
        let left = try Bool.fetchOne(
            db, sql: "SELECT EXISTS (SELECT 1 FROM \(Schema.historyPlace) WHERE searchOrder IS NULL)") ?? false
        guard !left else { return false }
        let triggers = try String.fetchAll(db, sql: """
            SELECT name FROM sqlite_master
            WHERE type = 'trigger' AND tbl_name = ? AND sql LIKE '%' || ? || '%'
            """, arguments: [Schema.historyPlace, Schema.historySearch])
        for trigger in triggers {
            try db.execute(sql: "DROP TRIGGER \(trigger.quotedDatabaseIdentifier)")
        }
        try db.execute(sql: "DROP TABLE \(Schema.historySearch.quotedDatabaseIdentifier)")
        return true
    }
}

/// Which history index the address bar reads, shared by every reader of one database.
final class HistoryIndexState: Sendable {
    private let moving: Atomic<Bool>

    init(moving: Bool) {
        self.moving = Atomic(moving)
    }

    var isMoving: Bool { moving.load(ordering: .acquiring) }

    func finish() { moving.store(false, ordering: .releasing) }

    /// 0: the read's snapshot decides; 1: the first index while it exists; 2: the ordered one.
    private let forced = Atomic<Int>(0)

    func readFirstIndex() { forced.store(1, ordering: .releasing) }

    func readOrderedIndex() { forced.store(2, ordering: .releasing) }

    /// Whether a read in `db` has to use the first index: whether it exists in the read's own
    /// snapshot. Never the in-memory flag, which can run ahead of a snapshot taken just before the
    /// last batch committed. The schema is cached per connection, so the check is a lookup.
    func readsFirstIndex(_ db: Database) throws -> Bool {
        switch forced.load(ordering: .acquiring) {
        case 2: false
        default: try HistorySearchIndex.isMoving(in: db)
        }
    }
}

extension AppDatabase {
    /// Moves pages recorded before the frecency-ordered index into it,
    /// `FixedChoices.searchIndexBatch` at a time, each batch its own short write so visits never
    /// wait long behind it. Resumes where an earlier run stopped. The address bar switches indexes
    /// at the last batch.
    func moveHistoryIntoOrderedIndex(batch: Int = FixedChoices.searchIndexBatch) async throws {
        guard historyIndex.isMoving else { return }
        while true {
            try Task.checkCancellation()
            let done = try await writer.write { db in
                _ = try HistorySearchIndex.assignOrder(limit: batch, in: db)
                return try HistorySearchIndex.finishIfDone(in: db)
            }
            if done {
                historyIndex.finish()
                return
            }
            await Task.yield()
        }
    }

    func scheduleHistoryIndexMove() {
        guard historyIndex.isMoving else { return }
        Task(priority: .utility) {
            try? await Task.sleep(for: FixedChoices.maintenanceLaunchDelay)
            // If this fails, the move resumes at the next launch.
            do { try await self.moveHistoryIntoOrderedIndex() } catch { WriteFailures.note("storage.historyIndexMove", error) }
        }
    }
}
