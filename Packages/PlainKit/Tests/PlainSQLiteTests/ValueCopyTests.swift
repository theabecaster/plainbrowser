import Foundation
import Testing

/// `Values/` is a copy of S0's GRDB 7.12 value oracle (`StorageTests/Goldens`), so this target
/// builds and runs alone (design section 8, "Package and fixture rules"; deviation C1). The two
/// copies must stay byte-identical: a regenerated golden is copied here in the same commit.
@Suite struct ValueCopyTests {
    @Test(arguments: ["values.json", "date-parser.json"])
    func copyEqualsStepZerosGolden(_ name: String) throws {
        let copy = try #require(Bundle.module.url(forResource: "Values/\(name)", withExtension: nil))
        let golden = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "StorageTests/Goldens/\(name)")
        #expect(try Data(contentsOf: copy) == Data(contentsOf: golden), "PlainSQLiteTests/Values/\(name) differs from S0's")
    }
}
