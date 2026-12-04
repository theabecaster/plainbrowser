import Foundation
import PlainSQLite
import Testing

/// The gate itself: what it lets through and what it rejects.
@Suite struct SQLGateTests {
    private func statement(_ sql: String, readonly: Bool = false, expanded: String? = nil) -> CapturedStatement {
        CapturedStatement(
            index: 0, kind: SQLGate.kind(of: sql, nested: sql.hasPrefix("-- TRIGGER")), sql: sql, expanded: expanded ?? sql, parameterNames: [],
            readonly: readonly, decodedArguments: [], typedArguments: nil)
    }

    private var write: [CapturedStatement] {
        [statement("BEGIN IMMEDIATE TRANSACTION"), statement("INSERT INTO t VALUES (1)"),
         statement("-- TRIGGER t_ai"), statement("INSERT INTO t VALUES (2)"), statement("COMMIT TRANSACTION")]
    }

    private var read: [CapturedStatement] {
        [statement("PRAGMA query_only = 1"), statement("BEGIN DEFERRED TRANSACTION"),
         statement("SELECT * FROM t", readonly: true), statement("COMMIT TRANSACTION"), statement("PRAGMA query_only = 0")]
    }

    @Test func everyGoldenPassesAgainstItself() throws {
        let allowance = try SQLGate.allowance()
        let folder = Goldens.bundled("Goldens", "transcripts")
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            let transcript = try JSONDecoder().decode(Transcript.self, from: Data(contentsOf: file))
            for step in transcript.steps {
                let problems = SQLGate.compare(golden: step.statements, candidate: step.statements, allowance: allowance)
                #expect(problems.isEmpty, "\(file.lastPathComponent) / \(step.call): \(problems)")
            }
        }
    }

    /// The scenario gate (what `ScenarioRun.finish` runs) on a real golden: allowed spellings
    /// pass; a write moved out of its transaction, a changed binding or a changed result fail.
    @Test func theScenarioGateAppliesTheAllowanceAndNothingElse() throws {
        let golden = try JSONDecoder().decode(
            Transcript.self, from: Data(contentsOf: Goldens.bundled("Goldens", "transcripts/Tabs.json")))
        #expect(try TranscriptGate.compare(golden: golden, candidate: golden).isEmpty)
        let save = try #require(golden.steps.firstIndex { $0.statements.first?.sql == "BEGIN IMMEDIATE TRANSACTION" })
        let read = try #require(golden.steps.firstIndex { $0.statements.first?.kind == .readWrapper })

        var respelled = golden
        respelled.steps[save].statements[0].sql = "BEGIN IMMEDIATE"
        respelled.steps[read].statements[0].sql = "PRAGMA query_only=1"
        #expect(try TranscriptGate.compare(golden: golden, candidate: respelled).isEmpty)

        var moved = golden
        let begin = moved.steps[save].statements.remove(at: 0)
        moved.steps[save].statements.insert(begin, at: 2)
        #expect(try !TranscriptGate.compare(golden: golden, candidate: moved).isEmpty)

        var rebound = golden
        let write = try #require(rebound.steps[save].statements.firstIndex { $0.kind == .application })
        rebound.steps[save].statements[write].expanded += " "
        #expect(try !TranscriptGate.compare(golden: golden, candidate: rebound).isEmpty)

        var unwrapped = golden
        unwrapped.steps[read].statements.removeAll { $0.kind == .readWrapper }
        #expect(try !TranscriptGate.compare(golden: golden, candidate: unwrapped).isEmpty)

        var answered = golden
        answered.steps[read].result = .null
        #expect(try !TranscriptGate.compare(golden: golden, candidate: answered).isEmpty)
    }

    @Test func spellingsInTheAllowancePass() throws {
        let allowance = try SQLGate.allowance()
        var candidate = write
        candidate[0] = statement("BEGIN IMMEDIATE")
        candidate[4] = statement("COMMIT")
        #expect(SQLGate.compare(golden: write, candidate: candidate, allowance: allowance).isEmpty)
        var wrapped = read
        wrapped[0] = statement("PRAGMA query_only=1")
        wrapped[4] = statement("PRAGMA query_only = OFF")
        #expect(SQLGate.compare(golden: read, candidate: wrapped, allowance: allowance).isEmpty)
    }

    @Test func aWriteMovedOutOfItsTransactionFails() throws {
        let allowance = try SQLGate.allowance()
        let moved = [write[1], write[2], write[0], write[3], write[4]]
        #expect(!SQLGate.compare(golden: write, candidate: moved, allowance: allowance).isEmpty)
        let split = [write[0], write[1], write[2], write[4], statement("BEGIN IMMEDIATE TRANSACTION"), write[3], write[4]]
        #expect(!SQLGate.compare(golden: write, candidate: split, allowance: allowance).isEmpty)
        var deferred = write
        deferred[0] = statement("BEGIN DEFERRED TRANSACTION")
        #expect(!SQLGate.compare(golden: write, candidate: deferred, allowance: allowance).isEmpty)
    }

    @Test func theReadWrapperIsRequiredAndMustBracketOneReadTransaction() throws {
        let allowance = try SQLGate.allowance()
        let bare = Array(read[1 ... 3])
        #expect(!SQLGate.compare(golden: read, candidate: bare, allowance: allowance).isEmpty)
        var writing = read
        writing[2] = statement("DELETE FROM t")
        #expect(!SQLGate.compare(golden: read, candidate: writing, allowance: allowance).isEmpty)
        let unclosed = Array(read[0 ... 3])
        #expect(!SQLGate.compare(golden: read, candidate: unclosed, allowance: allowance).isEmpty)
    }

    @Test func sortingKeepsBoundariesAndGroups() {
        let a = statement("INSERT INTO t VALUES (?)", expanded: "INSERT INTO t VALUES (2)")
        let b = statement("INSERT INTO t VALUES (?)", expanded: "INSERT INTO t VALUES (1)")
        let trigger = statement("-- TRIGGER t_ai")
        let other = statement("DELETE FROM u")
        let list = [statement("BEGIN IMMEDIATE TRANSACTION"), a, trigger, b, trigger, other, a, statement("COMMIT TRANSACTION")]
        let sorted = SQLGate.sortingIndependentRuns(list).map(\.expanded)
        #expect(sorted == [
            "BEGIN IMMEDIATE TRANSACTION", "INSERT INTO t VALUES (1)", "-- TRIGGER t_ai", "INSERT INTO t VALUES (2)",
            "-- TRIGGER t_ai", "DELETE FROM u", "INSERT INTO t VALUES (2)", "COMMIT TRANSACTION",
        ])
    }
}

/// The input rule's own cases: an ambiguous REAL whose expansion is short, a declared witness on
/// a short rendering, a cut TEXT, and a witness that never applies.
@Suite struct ScenarioInputCheckTests {
    private func step(_ sql: String, _ expanded: String, table: TableDump) -> RawStep {
        RawStep(
            call: "write", result: .null,
            statements: [RawStatement(sql: sql, expanded: expanded, parameterNames: [nil, nil], readonly: false)],
            tables: ["z": table])
    }

    private let insert = "INSERT INTO z (k, v) VALUES (?, ?)"
    private let near = 1.0000000000000002

    @Test func aShortExpansionOfAnAmbiguousRealNeedsItsWitness() {
        let inputs = ScenarioInputs()
        _ = inputs.real(near)
        let table = TableDump(columns: ["k", "v"], rows: [["text:" + Exact.hex("a".utf8), "real:" + Exact.bits(near)]])
        let raw = step(insert, "INSERT INTO z (k, v) VALUES ('a', 1.0)", table: table)
        withKnownIssue("no witness: 1.0 is flagged although it has 2 digits") {
            ScenarioInputCheck.run(scenario: "t", steps: [raw], inputs: inputs, witnesses: [])
        }
        let witness = Witness(step: nil, sqlPrefix: insert, parameter: 2, target: .cell(table: "z", column: "v", key: [("k", 1)]))
        ScenarioInputCheck.run(scenario: "t", steps: [raw], inputs: inputs, witnesses: [witness])
    }

    @Test func aDeclaredWitnessThatDisagreesFailsWhateverTheDigits() {
        let inputs = ScenarioInputs()
        _ = inputs.real(1.5)
        let table = TableDump(columns: ["k", "v"], rows: [["text:" + Exact.hex("a".utf8), "real:" + Exact.bits(2.5)]])
        let raw = step(insert, "INSERT INTO z (k, v) VALUES ('a', 1.5)", table: table)
        let witness = Witness(step: nil, sqlPrefix: insert, parameter: 2, target: .cell(table: "z", column: "v", key: [("k", 1)]))
        withKnownIssue("the stored 2.5 does not render to 1.5") {
            ScenarioInputCheck.run(scenario: "t", steps: [raw], inputs: inputs, witnesses: [witness])
        }
    }

    @Test func aTextCutAtANulIsFlagged() {
        let inputs = ScenarioInputs()
        _ = inputs.text("ab\u{0}cd")
        let table = TableDump(columns: ["k", "v"], rows: [["text:" + Exact.hex("a".utf8), "text:" + Exact.hex("ab\u{0}cd".utf8)]])
        let raw = step(insert, "INSERT INTO z (k, v) VALUES ('a', 'ab')", table: table)
        withKnownIssue("'ab' may be the cut input") {
            ScenarioInputCheck.run(scenario: "t", steps: [raw], inputs: inputs, witnesses: [])
        }
        let witness = Witness(step: nil, sqlPrefix: insert, parameter: 2, target: .cell(table: "z", column: "v", key: [("k", 1)]))
        ScenarioInputCheck.run(scenario: "t", steps: [raw], inputs: inputs, witnesses: [witness])
    }

    @Test func aWitnessThatNeverAppliesFails() {
        let witness = Witness(step: nil, sqlPrefix: "UPDATE nothing", parameter: 1, target: .result(path: []))
        withKnownIssue("unused witness") {
            ScenarioInputCheck.run(scenario: "t", steps: [], inputs: ScenarioInputs(), witnesses: [witness])
        }
    }
}

/// Engine traffic is dropped only in SQLite's exact shapes, on a live connection.
@Suite struct EngineTrafficTests {
    @Test func nearMissesAreApplicationSQL() {
        #expect(SQLGate.isEngineInternal("SELECT k, v FROM 'main'.'tabSearch_config'", nested: false))
        #expect(SQLGate.isEngineInternal("-- SELECT k, v FROM 'main'.'tabSearch_config'", nested: true))
        #expect(SQLGate.isEngineInternal("-- PRAGMA 'main'.data_version", nested: true))
        #expect(SQLGate.isEngineInternal("-- REPLACE INTO 'main'.'tabSearch_data'(id, block) VALUES(?,?)", nested: true))
        // Not nested: a top-level statement is never engine traffic, except the config read.
        #expect(!SQLGate.isEngineInternal("-- PRAGMA 'main'.data_version", nested: false))
        #expect(!SQLGate.isEngineInternal("-- explanation\nSELECT * FROM tab", nested: false))
        // Matching text that is not the whole statement.
        #expect(!SQLGate.isEngineInternal("SELECT k, v FROM 'main'.'tabSearch_config' WHERE k = 'x'", nested: false))
        #expect(!SQLGate.isEngineInternal("SELECT 'SELECT k, v FROM ''main''.''t_config'''", nested: false))
        #expect(!SQLGate.isEngineInternal("INSERT INTO note (text) VALUES ('main''.''t_data')", nested: false))
        // A trigger program's statement is kept, and its marker is a trigger.
        #expect(!SQLGate.isEngineInternal(#"-- INSERT INTO "tabSearch"("rowid", "title", "url") VALUES (new."rowid", new."title", new."url")"#, nested: true))
        #expect(SQLGate.kind(of: "-- TRIGGER sync_tab_ai", nested: true) == .trigger)
        #expect(SQLGate.kind(of: "-- TRIGGER sync_tab_ai", nested: false) == .application)
        #expect(SQLGate.kind(of: "-- why\nBEGIN IMMEDIATE TRANSACTION", nested: false) == .transaction)
    }

    @Test func applicationSQLWithCommentsAndLiteralsIsCapturedAndFTSInternalsAreNot() async throws {
        let database = try InMemoryDatabase()
        try await database.write { db in
            try db.execute(sql: "CREATE TABLE note (id INTEGER PRIMARY KEY, text TEXT)")
            try db.execute(sql: "CREATE VIRTUAL TABLE noteSearch USING fts5(text, content='note', content_rowid='id')")
            try db.execute(sql: """
                CREATE TRIGGER note_ai AFTER INSERT ON note BEGIN
                INSERT INTO noteSearch(rowid, text) VALUES (new.id, new.text); END
                """)
        }
        let recorder = try SQLRecorder(writer: database)
        try await database.writeWithoutTransaction { db in
            try db.execute(sql: "-- explanation\nSELECT count(*) FROM note")
            try db.execute(sql: "INSERT INTO note (text) VALUES ('SELECT k, v FROM ''main''.''noteSearch_config''')")
            try db.execute(sql: "SELECT 'x' AS \"-- PRAGMA 'main'.data_version\"")
        }
        let captured = recorder.take()
        try recorder.detach()
        let sql = captured.map(\.sql)
        #expect(sql.contains("-- explanation\nSELECT count(*) FROM note"))
        #expect(sql.contains("INSERT INTO note (text) VALUES ('SELECT k, v FROM ''main''.''noteSearch_config''')"))
        #expect(sql.contains("SELECT 'x' AS \"-- PRAGMA 'main'.data_version\""))
        #expect(sql.contains("-- TRIGGER note_ai"))
        #expect(sql.contains("-- INSERT INTO noteSearch(rowid, text) VALUES (new.id, new.text)"))
        #expect(!sql.contains { $0.contains("'main'.'noteSearch_") && $0.hasPrefix("-- ") })
        #expect(captured.first { $0.sql.hasPrefix("-- explanation") }?.nested == false)
    }
}
