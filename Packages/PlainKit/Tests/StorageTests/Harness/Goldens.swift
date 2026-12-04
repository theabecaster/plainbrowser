import Foundation
import Testing

/// Checked-in goldens. Tests compare against the copies in the test bundle; with
/// `PLAIN_REGENERATE_GOLDENS=1` they write the source copies instead and fail, so the diff is
/// reviewed before it is committed.
enum Goldens {
    static var regenerating: Bool { ProcessInfo.processInfo.environment["PLAIN_REGENERATE_GOLDENS"] == "1" }
    static var regeneratingFixtures: Bool { ProcessInfo.processInfo.environment["PLAIN_REGENERATE_FIXTURES"] == "1" }

    /// `Tests/StorageTests` in the source tree.
    static let sourceDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

    static func bundled(_ folder: String, _ relative: String) -> URL {
        Bundle.module.resourceURL!.appending(path: folder).appending(path: relative)
    }

    static func encode(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(value)
        data.append(0x0A)
        return data
    }

    /// Compares `value` with `Goldens/<relative>`, or writes it there when regenerating.
    static func check<T: Codable & Equatable>(
        _ value: T, _ relative: String, sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let actual = try encode(value)
        if regenerating {
            let url = sourceDirectory.appending(path: "Goldens").appending(path: relative)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try actual.write(to: url)
            Issue.record("Regenerated Goldens/\(relative): review the diff, then run again without PLAIN_REGENERATE_GOLDENS", sourceLocation: sourceLocation)
            return
        }
        let url = bundled("Goldens", relative)
        guard let data = try? Data(contentsOf: url) else {
            Issue.record("Missing golden Goldens/\(relative); run with PLAIN_REGENERATE_GOLDENS=1", sourceLocation: sourceLocation)
            return
        }
        let expected = try JSONDecoder().decode(T.self, from: data)
        guard expected != value else { return }
        Issue.record("Goldens/\(relative) differs:\n\(diff(String(decoding: data, as: UTF8.self), String(decoding: actual, as: UTF8.self)))", sourceLocation: sourceLocation)
    }

    /// The first differing lines, with a little context.
    static func diff(_ expected: String, _ actual: String) -> String {
        let a = expected.split(separator: "\n", omittingEmptySubsequences: false)
        let b = actual.split(separator: "\n", omittingEmptySubsequences: false)
        guard let first = zip(a, b).enumerated().first(where: { $0.element.0 != $0.element.1 })?.offset ?? (a.count == b.count ? nil : min(a.count, b.count)) else {
            return "(same text; decoded values differ)"
        }
        let range = max(0, first - 4) ..< first + 6
        let lines = range.map { index in
            let left = index < a.count ? String(a[index]) : "<end>"
            let right = index < b.count ? String(b[index]) : "<end>"
            return left == right ? "  \(left)" : "- \(left)\n+ \(right)"
        }
        return "line \(first + 1):\n" + lines.joined(separator: "\n")
    }
}
