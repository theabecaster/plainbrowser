import BrowserCore
import Foundation
#if canImport(CoreSpotlight)
import CoreSpotlight
#endif

/// Plain puts nothing in Spotlight (`FixedChoices.spotlightGetsNoPages`). This is the one call
/// left on the index: emptying what builds before 2026-12-18 put there (their favorites), and what
/// iOS kept of Plain's activities. The seam tests replace.
public protocol SpotlightClearing: Sendable {
    /// Removes everything Plain put in Spotlight, and every activity iOS saved for it.
    func deleteAll() async throws
}

/// An isolated test run's Spotlight: takes the call and does nothing, so a UI or perf run on the
/// owner's phone never clears their Spotlight.
public struct IsolatedSpotlightIndex: SpotlightClearing {
    public init() {}
    public func deleteAll() async throws {}
}

#if canImport(CoreSpotlight)
/// Core Spotlight's default index, on device only.
///
/// An isolated test run (`TestIsolation`) never touches it. The app also gives an isolated run
/// `IsolatedSpotlightIndex` instead (`SystemSync.live`); this guard is the second line.
public struct CoreSpotlightIndex: SpotlightClearing {
    public init() {}

    /// The index could not be reached: nothing was cleared, so the one-time clear tries again.
    public struct Unavailable: Error {}

    public func deleteAll() async throws {
        guard !TestIsolation.isActive else { return }
        guard CSSearchableIndex.isIndexingAvailable() else { throw Unavailable() }
        try await CSSearchableIndex.default().deleteAllSearchableItems()
        #if os(iOS)
        // Handoff activities are never eligible for search, so this is a safety net: whatever iOS
        // kept of Plain's activities goes too.
        await NSUserActivity.deleteAllSavedUserActivities()
        #endif
    }
}
#endif

/// Empties Spotlight once per installed build, for what builds before 2026-12-18 indexed: each
/// favorite's name and address. Done when the marker file next to the shared favorites file names
/// this build and no older build's record (`spotlight.json`) is there. An older build installed in
/// between indexes again (and writes that record, unless it stopped halfway): the next update
/// clears again either way, and the record alone brings the clear back at once. A failed clear, or
/// a record that could not be deleted, writes no marker, so the next launch tries again. Without a
/// folder (no App Group) it runs on every launch: one cheap call that finds nothing.
struct OldSpotlightCleanup: Sendable {
    let index: any SpotlightClearing
    /// The folder the marker and the old builds' record (`spotlight.json`) live in.
    let folder: URL?
    /// This app's build, written in the marker.
    let build: String

    static let markerName = "spotlight-cleared"
    static let oldRecordName = "spotlight.json"

    /// Whether this build still has to clear.
    var isNeeded: Bool {
        guard let folder else { return true }
        let marker = try? String(contentsOf: folder.appending(path: Self.markerName), encoding: .utf8)
        return marker != build
            || FileManager.default.fileExists(atPath: folder.appending(path: Self.oldRecordName).path(percentEncoded: false))
    }

    /// Clears when needed. Returns whether Spotlight was cleared now.
    @discardableResult
    func runIfNeeded() async throws -> Bool {
        guard isNeeded else { return false }
        try await index.deleteAll()
        guard let folder else { return true }
        do {
            try FileManager.default.removeItem(at: folder.appending(path: Self.oldRecordName))
        } catch CocoaError.fileNoSuchFile {
            // No older build wrote one: nothing to delete.
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(build.utf8).write(to: folder.appending(path: Self.markerName), options: .atomic)
        return true
    }
}
