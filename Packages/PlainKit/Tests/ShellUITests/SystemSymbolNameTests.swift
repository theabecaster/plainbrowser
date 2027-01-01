#if canImport(UIKit)
import Foundation
import Testing
import UIKit

/// UIKit and SwiftUI draw nothing for a symbol name the system does not have, and say nothing.
@MainActor
struct SystemSymbolNameTests {
    /// Names written out at the call, both sides of a `? :` too. Names built or passed on are not read.
    @Test func everyNameWrittenInTheCodeExists() throws {
        let package = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sources = package.appending(path: "Sources")
        let call = /(?:systemName|systemImage|systemSymbolName):\s*(?:[^"(),\n]*\?\s*)?"([^"\\]+)"(?:\s*:\s*"([^"\\]+)")?/
        var places: [String: String] = [:]
        for case let file as URL in try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        where file.pathExtension == "swift" {
            for match in try String(contentsOf: file, encoding: .utf8).matches(of: call) {
                places[String(match.1)] = file.lastPathComponent
                if let other = match.2 { places[String(other)] = file.lastPathComponent }
            }
        }
        #expect(places.count > 50, "the names are not found in the code any more")
        let missing = places.filter { UIImage(systemName: $0.key) == nil }
        #expect(missing.isEmpty, "no such symbol: \(missing)")
    }
}
#endif
