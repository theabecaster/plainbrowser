/// `?,?,?`: `count` question marks joined by commas.
package func databaseQuestionMarks(count: Int) -> String {
    Array(repeating: "?", count: count).joined(separator: ",")
}

extension String {
    /// The string as a double-quoted SQL identifier, inner quotes doubled: `a"b` gives `"a""b"`.
    package var quotedDatabaseIdentifier: String {
        "\"" + replacing("\"", with: "\"\"") + "\""
    }
}
