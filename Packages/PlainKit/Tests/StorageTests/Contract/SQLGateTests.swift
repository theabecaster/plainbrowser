import Foundation
import Testing

/// The gate itself: what it lets through and what it rejects.
@Suite struct SQLGateTests {
    private func statement(_ sql: String, readonly: Bool = false, expanded: String? = nil) -> CapturedStatement {
        CapturedStatement(
            index: 0, kind: SQLGate.kind(of: sql), sql: sql, expanded: expanded ?? sql, parameterNames: [],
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

    @Test func engineInternalTrafficIsNotContractual() {
        #expect(SQLGate.isEngineInternal("-- SELECT k, v FROM 'main'.'tabSearch_config'"))
        #expect(SQLGate.isEngineInternal("SELECT k, v FROM 'main'.'historySearch_config'"))
        #expect(SQLGate.isEngineInternal("-- PRAGMA 'main'.data_version"))
        #expect(!SQLGate.isEngineInternal("-- TRIGGER sync_tab_ai"))
        #expect(!SQLGate.isEngineInternal("SELECT * FROM tabSearch WHERE tabSearch MATCH ?"))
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
