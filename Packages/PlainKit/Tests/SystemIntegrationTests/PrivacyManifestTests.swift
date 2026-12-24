import Foundation
import Testing

/// Every executable Plain ships has a privacy manifest that gives a reason for each
/// required-reason API its code uses (docs/app-store-readiness.md, "Privacy manifests"). App Store
/// Connect refuses an upload without them. The test reads the sources each target links and its
/// `PrivacyInfo.xcprivacy`, so a new use of, say, `systemUptime` fails here, not at upload.
@Suite struct PrivacyManifestTests {
    /// The repository's root, from this file's place in it.
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    /// Each shipped target: its own folder and the PlainKit modules it links (project.yml and
    /// Package.swift). The app links every module.
    private static let targets: [(folder: String, modules: [String])] = [
        ("Plain", allModules),
        ("PlainWidgets", ["WidgetUI", "PlainShared", "DesignSystem", "BrowserCore", "PerfSignposts"]),
        ("PlainNotifications", ["Messages", "MessagesCore", "BrowserCore", "PerfSignposts", "PlainSQLite"]),
        ("PlainShare", ["Messages", "MessagesCore", "BrowserCore", "PerfSignposts", "PlainSQLite", "DesignSystem"]),
    ]

    private static var allModules: [String] {
        let sources = root.appending(path: "Packages/PlainKit/Sources")
        return ((try? FileManager.default.contentsOfDirectory(atPath: sources.path)) ?? []).filter { !$0.hasPrefix(".") }
    }

    /// Apple's required-reason categories and the calls that put a target in each
    /// (developer.apple.com, "Describing use of required reason API").
    private static let categories: [(category: String, calls: [String])] = [
        ("NSPrivacyAccessedAPICategoryUserDefaults", ["UserDefaults"]),
        ("NSPrivacyAccessedAPICategoryFileTimestamp", [
            ".creationDate", ".modificationDate", "fileModificationDate", "contentModificationDateKey",
            "creationDateKey", "attributesOfItem", "getattrlist", "fstat(", "lstat(", "fstatat(",
        ]),
        ("NSPrivacyAccessedAPICategorySystemBootTime", ["systemUptime", "mach_absolute_time"]),
        ("NSPrivacyAccessedAPICategoryDiskSpace", [
            "volumeAvailableCapacity", "volumeTotalCapacity", "systemFreeSize", "systemSize", "statfs(", "statvfs(",
        ]),
        ("NSPrivacyAccessedAPICategoryActiveKeyboards", ["activeInputModes"]),
    ]

    /// The text of every Swift, C and Objective-C source under the folders, comments included
    /// (a mention in a comment only over-declares, which is allowed).
    private static func sources(in folders: [URL]) -> String {
        var text = ""
        for folder in folders {
            guard let walk = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil) else { continue }
            for case let file as URL in walk where ["swift", "c", "m", "h"].contains(file.pathExtension) {
                text += (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            }
        }
        return text
    }

    private static func manifest(of folder: String) throws -> [String: Any] {
        let url = root.appending(path: "\(folder)/PrivacyInfo.xcprivacy")
        let data = try Data(contentsOf: url)
        return try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    @Test(arguments: targets.map(\.folder))
    func everyRequiredReasonAPIHasAReason(folder: String) throws {
        let target = try #require(Self.targets.first { $0.folder == folder })
        let manifest = try Self.manifest(of: folder)
        #expect(manifest["NSPrivacyTracking"] as? Bool == false)
        let declared = (manifest["NSPrivacyAccessedAPITypes"] as? [[String: Any]] ?? []).reduce(into: [String: [String]]()) {
            $0[$1["NSPrivacyAccessedAPIType"] as? String ?? ""] = $1["NSPrivacyAccessedAPITypeReasons"] as? [String] ?? []
        }
        let folders = [Self.root.appending(path: folder)]
            + target.modules.map { Self.root.appending(path: "Packages/PlainKit/Sources/\($0)") }
        let text = Self.sources(in: folders)
        #expect(text.count > 1000, "no sources read for \(folder)")
        for (category, calls) in Self.categories {
            let used = calls.filter { text.contains($0) }
            if !used.isEmpty {
                #expect(declared[category]?.isEmpty == false, "\(folder) uses \(used) but its manifest has no reason for \(category)")
            }
        }
    }

    /// The app declares what its server collects, never for tracking (the App Store privacy
    /// answers in docs/app-store-readiness.md repeat it).
    @Test func theAppDeclaresWhatItCollectsAndNeverTracks() throws {
        let manifest = try Self.manifest(of: "Plain")
        let collected = try #require(manifest["NSPrivacyCollectedDataTypes"] as? [[String: Any]])
        #expect(!collected.isEmpty)
        for entry in collected {
            #expect(entry["NSPrivacyCollectedDataTypeTracking"] as? Bool == false)
        }
        #expect((manifest["NSPrivacyTrackingDomains"] as? [String])?.isEmpty == true)
    }
}
