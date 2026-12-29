import Foundation
@testable import MessagesCore
import SQLite3
import Testing

/// The name Messages shows: the profile's name, else the handle without Plain's `plain.` namespace.
@Suite struct ShownNameTests {
    @Test func theNameWinsThenTheBareHandle() {
        #expect(ShownName.of(name: "Ana", handle: "plain.ana") == "Ana")
        #expect(ShownName.of(name: "  ", handle: "plain.ana") == "ana")
        #expect(ShownName.of(name: "\n", handle: "plain.ana") == "ana")
        #expect(ShownName.of(name: nil, handle: "plain.robin") == "robin")
        #expect(ShownName.of(name: nil, handle: "Plain.Kai") == "Kai")
        #expect(ShownName.of(name: nil, handle: "abe") == "abe")
        // Plain Team, on a device its profile never came to; a name it set wins.
        #expect(ShownName.of(name: nil, handle: "plain.team") == "Plain Team")
        #expect(ShownName.of(name: "Team Plain", handle: "plain.team") == "Team Plain")
        #expect(ShownName.of(name: nil, handle: "team") == "team")
        // Only the namespace goes: a handle that is only the prefix, or merely starts with "plain", stays.
        #expect(ShownName.of(name: nil, handle: "plain.") == "plain.")
        #expect(ShownName.of(name: nil, handle: "plainly") == "plainly")
    }

    /// The SQL form gives the same answers as the Swift one.
    @Test func theSQLFormAgrees() throws {
        var db: OpaquePointer?
        #expect(sqlite3_open(":memory:", &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let cases: [(String?, String)] = [("Ana", "plain.ana"), (" ", "plain.ana"), ("\n\t", "plain.ana"), (" Ana\n", "x"), (nil, "plain.robin"), (nil, "Plain.Kai"), (nil, "abe"), (nil, "plain.team"), ("X", "plain.team"), (nil, "team"), (nil, "plain."), (nil, "plainly")]
        for (name, handle) in cases {
            var statement: OpaquePointer?
            let sql = "SELECT \(ShownName.sql(name: "?1", handle: "?2"))"
            #expect(sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK)
            defer { sqlite3_finalize(statement) }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            if let name { sqlite3_bind_text(statement, 1, name, -1, transient) } else { sqlite3_bind_null(statement, 1) }
            sqlite3_bind_text(statement, 2, handle, -1, transient)
            #expect(sqlite3_step(statement) == SQLITE_ROW)
            let got = String(cString: sqlite3_column_text(statement, 0))
            #expect(got == ShownName.of(name: name, handle: handle), "\(String(describing: name)) / \(handle)")
        }
    }
}
